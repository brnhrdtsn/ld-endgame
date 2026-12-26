"""Dependency-free preference/status UI with optional replay-owner status.

Run: python -m hps.audio_web --settings /path/to/audio-settings.json
Bind defaults to loopback. An explicit LAN bind exposes this unauthenticated
local-device UI; it is not an Internet service. RF capture is explicitly enabled
with --rf-capture-dir and uses the installed bounded capture client.
"""
import argparse
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import ssl
import subprocess
import threading
import time
from urllib.parse import urlsplit
from hps.audio_selection import SOURCES
from hps.cea608_decoder import CC_MODES, Cea608Decoder, parse_video_cc_sysfs
from hps.disc_health import AutoIre0Controller, DiscHealthLogger, parse_video_health_sysfs
from hps.osd_renderer import render_osd_payload
from hps.rf_eq_solver import RfEqAutoController, parse_video_rf_eq_sysfs, rho_db_to_b5_slope
from hps.vbi_decoder import parse_vbi_sysfs, parse_wss_sysfs

PREFERENCES = ("auto", *SOURCES)
RESAMPLERS = ("best", "medium", "cubic")
AC3_OUTPUTS = ("stereo", "bitstream")
DTS_OUTPUTS = ("stereo", "bitstream")
ANALOG_CX_MODES = ("auto", "on", "off")
ANALOG_CHANNELS = ("stereo", "left", "right")
LIP_SYNC_MIN_MS = -40
LIP_SYNC_MAX_MS = 150
ZOOM_MODES = (0, 1, 2)
ZOOM_VSTART_MIN = 0
ZOOM_VSTART_MAX = 120
ZOOM_VSTART_DEFAULT = 60
EDGE_MASK_MODES = (0, 1, 2, 3)
DNR_MODES = (0, 1, 2, 3)
RF_MTF_MODES = (0, 1)
IRE0_MODES = (0, 1)
RF_EQ_MODES = ("off", "auto")
FM_WB_MODES = (0, 1)
PHASE2_MODES = (0, 1)
PICTURE_PRESETS = {
    "default": dict(
        dnr_y=1, dnr_c=2, dehalo=3, cti=2, rf_mtf=0,
        rf_eq="auto", fm_wb=1,
        rfsic=1, yc_align=1, asym_iq=1, cfl=1, b5_wiener=1,
    ),
    "noisy_clv": dict(
        dnr_y=2, dnr_c=3, dehalo=3, cti=2, rf_mtf=1,
        rf_eq="auto", fm_wb=0,
        rfsic=1, yc_align=1, asym_iq=1, cfl=1, b5_wiener=1,
    ),
    "animation": dict(
        dnr_y=1, dnr_c=2, dehalo=2, cti=3, rf_mtf=0,
        rf_eq="auto", fm_wb=1,
        rfsic=1, yc_align=1, asym_iq=1, cfl=1, b5_wiener=1,
    ),
    "raw": dict(
        dnr_y=0, dnr_c=0, dehalo=0, cti=0, rf_mtf=0,
        rf_eq="off", fm_wb=1,
        rfsic=0, yc_align=0, asym_iq=0, cfl=0, b5_wiener=0,
    ),
}
ETHADC_SETTINGS = Path("/var/lib/ld-endgame/ethadc.env")


def ethadc_enabled(path=ETHADC_SETTINGS):
    try:
        return "ETHADC_ENABLED=1" in path.read_text().splitlines()
    except FileNotFoundError:
        return False


def audio_resampler(settings, source, enabled):
    if enabled:
        return "cubic"
    return settings.resampler if source == "digital" else settings.analog_resampler


@contextmanager
def decoder_resampler(settings, source, runtime, ethadc_path=ETHADC_SETTINGS):
    """Reserve a non-cubic decoder until it exits, including its shutdown."""
    import fcntl
    with (runtime.parent / "ethadc-audio.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_SH)
        mode = audio_resampler(settings, source, ethadc_enabled(ethadc_path))
        if mode == "cubic":
            fcntl.flock(lock, fcntl.LOCK_UN)
        yield mode

class Settings:
    def __init__(self, path, runtime=None):
        self.path = Path(path)
        self.runtime = Path(runtime) if runtime else None
        self.lock = threading.Lock()
        self.preference = "digital"
        self.analog_resampler = "best"
        self.resampler = "best"
        self.ac3_output = "stereo"
        self.dts_output = "stereo"
        self.analog_cx = "auto"
        self.analog_channel = "stereo"
        self.lip_sync_ms = 0
        self.zoom_mode = 0
        self.zoom_vstart = ZOOM_VSTART_DEFAULT
        self.dnr_y = 0
        self.dnr_c = 0
        self.dehalo = 0
        self.cti = 0
        self.rf_mtf = 0
        self.ire0 = 0
        self.ire0_auto = False
        self.rf_eq = "off"
        self.fm_wb = 0
        self.rfsic = 0
        self.yc_align = 0
        self.asym_iq = 0
        self.cfl = 0
        self.b5_wiener = 0
        self.osd = False
        self.cc_mode = "off"
        self.auto_squeeze = True
        self.edge_mask = 0
        if self.path.exists():
            data = json.loads(self.path.read_text())
            if not isinstance(data, dict) or data.get("version") != 1 or data.get("preference") not in PREFERENCES:
                raise ValueError("Invalid saved audio settings")
            self.preference = data["preference"]
            self.resampler = data.get("resampler", "best")
            self.analog_resampler = data.get("analog_resampler", "best")
            self.ac3_output = data.get("ac3_output", "stereo")
            self.dts_output = data.get("dts_output", "stereo")
            self.analog_cx = data.get("analog_cx", "auto")
            self.analog_channel = data.get("analog_channel", "stereo")
            self.lip_sync_ms = data.get("lip_sync_ms", 0)
            self.zoom_mode = data.get("zoom_mode", 0)
            self.zoom_vstart = data.get("zoom_vstart", ZOOM_VSTART_DEFAULT)
            self.dnr_y = data.get("dnr_y", 0)
            self.dnr_c = data.get("dnr_c", 0)
            self.dehalo = data.get("dehalo", 0)
            self.cti = data.get("cti", 0)
            self.rf_mtf = data.get("rf_mtf", 0)
            self.ire0 = data.get("ire0", 0)
            self.ire0_auto = data.get("ire0_auto", False)
            self.rf_eq = data.get("rf_eq", "off")
            self.fm_wb = data.get("fm_wb", 0)
            self.rfsic = data.get("rfsic", 0)
            self.yc_align = data.get("yc_align", 0)
            self.asym_iq = data.get("asym_iq", 0)
            self.cfl = data.get("cfl", 0)
            self.b5_wiener = data.get("b5_wiener", 0)
            self.osd = data.get("osd", False)
            self.cc_mode = data.get("cc_mode", "off")
            self.auto_squeeze = data.get("auto_squeeze", True)
            self.edge_mask = data.get("edge_mask", 0)
            if self.analog_resampler not in RESAMPLERS:
                raise ValueError("Invalid saved analog resampler")
            if self.resampler not in RESAMPLERS:
                raise ValueError("Invalid saved digital resampler")
            if self.ac3_output not in AC3_OUTPUTS:
                raise ValueError("Invalid saved AC-3 output mode")
            if self.dts_output not in DTS_OUTPUTS:
                raise ValueError("Invalid saved DTS output mode")
            if self.analog_cx not in ANALOG_CX_MODES:
                raise ValueError("Invalid saved analog CX mode")
            if self.analog_channel not in ANALOG_CHANNELS:
                raise ValueError("Invalid saved analog channel mode")
            if type(self.lip_sync_ms) is not int or not (LIP_SYNC_MIN_MS <= self.lip_sync_ms <= LIP_SYNC_MAX_MS):
                raise ValueError("Invalid saved lip-sync delay")
            if type(self.zoom_mode) is not int or self.zoom_mode not in ZOOM_MODES:
                raise ValueError("Invalid saved zoom mode")
            if type(self.zoom_vstart) is not int or not (ZOOM_VSTART_MIN <= self.zoom_vstart <= ZOOM_VSTART_MAX):
                raise ValueError("Invalid saved zoom vertical offset")
            if type(self.dnr_y) is not int or self.dnr_y not in DNR_MODES:
                raise ValueError("Invalid saved luma DNR mode")
            if type(self.dnr_c) is not int or self.dnr_c not in DNR_MODES:
                raise ValueError("Invalid saved chroma DNR mode")
            if type(self.dehalo) is not int or self.dehalo not in DNR_MODES:
                raise ValueError("Invalid saved de-halo mode")
            if type(self.cti) is not int or self.cti not in DNR_MODES:
                raise ValueError("Invalid saved CTI mode")
            if type(self.rf_mtf) is not int or self.rf_mtf not in RF_MTF_MODES:
                raise ValueError("Invalid saved RF MTF mode")
            if type(self.ire0) is not int or self.ire0 not in IRE0_MODES:
                raise ValueError("Invalid saved black setup mode")
            if type(self.ire0_auto) is not bool:
                raise ValueError("Invalid saved auto black setup mode")
            if self.rf_eq not in RF_EQ_MODES:
                raise ValueError("Invalid saved RF EQ mode")
            if type(self.fm_wb) is not int or self.fm_wb not in FM_WB_MODES:
                raise ValueError("Invalid saved FM wideband mode")
            for p2_name, p2_val in (("rfsic", self.rfsic), ("yc_align", self.yc_align),
                                    ("asym_iq", self.asym_iq), ("cfl", self.cfl),
                                    ("b5_wiener", self.b5_wiener)):
                if type(p2_val) is not int or p2_val not in PHASE2_MODES:
                    raise ValueError(f"Invalid saved {p2_name} mode")
            if type(self.osd) is not bool:
                raise ValueError("Invalid saved OSD mode")
            if self.cc_mode not in CC_MODES:
                raise ValueError("Invalid saved closed captions mode")
            if type(self.auto_squeeze) is not bool:
                raise ValueError("Invalid saved auto-squeeze mode")
            if type(self.edge_mask) is not int or self.edge_mask not in EDGE_MASK_MODES:
                raise ValueError("Invalid saved overscan edge mask mode")

    def save(self, preference=None, *, resampler=None, analog_resampler=None, ac3_output=None, dts_output=None, analog_cx=None, analog_channel=None, lip_sync_ms=None, zoom_mode=None, zoom_vstart=None, dnr_y=None, dnr_c=None, dehalo=None, cti=None, rf_mtf=None, ire0=None, ire0_auto=None, rf_eq=None, fm_wb=None, rfsic=None, yc_align=None, asym_iq=None, cfl=None, b5_wiener=None, osd=None, cc_mode=None, auto_squeeze=None, edge_mask=None):
        if analog_resampler is not None and analog_resampler not in RESAMPLERS:
            raise ValueError("Unknown analog resampler")
        if resampler is not None and resampler not in RESAMPLERS:
            raise ValueError("Unknown digital resampler")
        if ac3_output is not None and ac3_output not in AC3_OUTPUTS:
            raise ValueError("Unknown AC-3 output mode")
        if dts_output is not None and dts_output not in DTS_OUTPUTS:
            raise ValueError("Unknown DTS output mode")
        if analog_cx is not None and analog_cx not in ANALOG_CX_MODES:
            raise ValueError("Unknown analog CX mode")
        if analog_channel is not None and analog_channel not in ANALOG_CHANNELS:
            raise ValueError("Unknown analog channel mode")
        if lip_sync_ms is not None and (type(lip_sync_ms) is not int or not (LIP_SYNC_MIN_MS <= lip_sync_ms <= LIP_SYNC_MAX_MS)):
            raise ValueError("Unknown lip-sync delay")
        if zoom_mode is not None and (type(zoom_mode) is not int or zoom_mode not in ZOOM_MODES):
            raise ValueError("Unknown zoom mode")
        if zoom_vstart is not None and (type(zoom_vstart) is not int or not (ZOOM_VSTART_MIN <= zoom_vstart <= ZOOM_VSTART_MAX)):
            raise ValueError("Unknown zoom vertical offset")
        if preference is not None and preference not in PREFERENCES:
            raise ValueError("Unknown preference")
        if dnr_y is not None and (type(dnr_y) is not int or dnr_y not in DNR_MODES):
            raise ValueError("Unknown luma DNR mode")
        if dnr_c is not None and (type(dnr_c) is not int or dnr_c not in DNR_MODES):
            raise ValueError("Unknown chroma DNR mode")
        if dehalo is not None and (type(dehalo) is not int or dehalo not in DNR_MODES):
            raise ValueError("Unknown de-halo mode")
        if cti is not None and (type(cti) is not int or cti not in DNR_MODES):
            raise ValueError("Unknown CTI mode")
        if rf_mtf is not None and (type(rf_mtf) is not int or rf_mtf not in RF_MTF_MODES):
            raise ValueError("Unknown RF MTF mode")
        if ire0 is not None and (type(ire0) is not int or ire0 not in IRE0_MODES):
            raise ValueError("Unknown black setup mode")
        if ire0_auto is not None and type(ire0_auto) is not bool:
            raise ValueError("Unknown auto black setup mode")
        if rf_eq is not None and rf_eq not in RF_EQ_MODES:
            raise ValueError("Unknown RF EQ mode")
        if fm_wb is not None and (type(fm_wb) is not int or fm_wb not in FM_WB_MODES):
            raise ValueError("Unknown FM wideband mode")
        for p2_name, p2_val in (("rfsic", rfsic), ("yc_align", yc_align),
                                ("asym_iq", asym_iq), ("cfl", cfl), ("b5_wiener", b5_wiener)):
            if p2_val is not None and (type(p2_val) is not int or p2_val not in PHASE2_MODES):
                raise ValueError(f"Unknown {p2_name} mode")
        if osd is not None and type(osd) is not bool:
            raise ValueError("Unknown OSD mode")
        if cc_mode is not None and cc_mode not in CC_MODES:
            raise ValueError("Unknown closed captions mode")
        if auto_squeeze is not None and type(auto_squeeze) is not bool:
            raise ValueError("Unknown auto-squeeze mode")
        if edge_mask is not None and (type(edge_mask) is not int or edge_mask not in EDGE_MASK_MODES):
            raise ValueError("Unknown overscan edge mask mode")
        with self.lock:
            preference = self.preference if preference is None else preference
            resampler = self.resampler if resampler is None else resampler
            analog_resampler = self.analog_resampler if analog_resampler is None else analog_resampler
            ac3_output = self.ac3_output if ac3_output is None else ac3_output
            dts_output = self.dts_output if dts_output is None else dts_output
            analog_cx = self.analog_cx if analog_cx is None else analog_cx
            analog_channel = self.analog_channel if analog_channel is None else analog_channel
            lip_sync_ms = self.lip_sync_ms if lip_sync_ms is None else lip_sync_ms
            zoom_mode = self.zoom_mode if zoom_mode is None else zoom_mode
            zoom_vstart = self.zoom_vstart if zoom_vstart is None else zoom_vstart
            dnr_y = self.dnr_y if dnr_y is None else dnr_y
            dnr_c = self.dnr_c if dnr_c is None else dnr_c
            dehalo = self.dehalo if dehalo is None else dehalo
            cti = self.cti if cti is None else cti
            rf_mtf = self.rf_mtf if rf_mtf is None else rf_mtf
            ire0 = self.ire0 if ire0 is None else ire0
            ire0_auto = self.ire0_auto if ire0_auto is None else ire0_auto
            rf_eq = self.rf_eq if rf_eq is None else rf_eq
            fm_wb = self.fm_wb if fm_wb is None else fm_wb
            rfsic = self.rfsic if rfsic is None else rfsic
            yc_align = self.yc_align if yc_align is None else yc_align
            asym_iq = self.asym_iq if asym_iq is None else asym_iq
            cfl = self.cfl if cfl is None else cfl
            b5_wiener = self.b5_wiener if b5_wiener is None else b5_wiener
            osd = self.osd if osd is None else osd
            cc_mode = self.cc_mode if cc_mode is None else cc_mode
            auto_squeeze = self.auto_squeeze if auto_squeeze is None else auto_squeeze
            edge_mask = self.edge_mask if edge_mask is None else edge_mask
            self.path.parent.mkdir(parents=True, exist_ok=True)
            temporary = self.path.with_name(self.path.name + ".tmp")
            try:
                with temporary.open("w", encoding="utf-8") as f:
                    json.dump(dict(version=1, preference=preference, resampler=resampler,
                                   analog_resampler=analog_resampler, ac3_output=ac3_output,
                                   dts_output=dts_output, analog_cx=analog_cx,
                                   analog_channel=analog_channel, lip_sync_ms=lip_sync_ms,
                                   zoom_mode=zoom_mode, zoom_vstart=zoom_vstart,
                                   dnr_y=dnr_y, dnr_c=dnr_c, dehalo=dehalo, cti=cti,
                                   rf_mtf=rf_mtf, ire0=ire0, ire0_auto=ire0_auto, rf_eq=rf_eq, fm_wb=fm_wb,
                                   rfsic=rfsic, yc_align=yc_align, asym_iq=asym_iq,
                                   cfl=cfl, b5_wiener=b5_wiener, osd=osd,
                                   cc_mode=cc_mode, auto_squeeze=auto_squeeze,
                                   edge_mask=edge_mask), f)
                    f.write("\n")
                    f.flush()
                    os.fsync(f.fileno())
                os.replace(temporary, self.path)
            finally:
                temporary.unlink(missing_ok=True)
            self.preference = preference
            self.resampler = resampler
            self.analog_resampler = analog_resampler
            self.ac3_output = ac3_output
            self.dts_output = dts_output
            self.analog_cx = analog_cx
            self.analog_channel = analog_channel
            self.lip_sync_ms = lip_sync_ms
            self.zoom_mode = zoom_mode
            self.zoom_vstart = zoom_vstart
            self.dnr_y = dnr_y
            self.dnr_c = dnr_c
            self.dehalo = dehalo
            self.cti = cti
            self.rf_mtf = rf_mtf
            self.ire0 = ire0
            self.ire0_auto = ire0_auto
            self.rf_eq = rf_eq
            self.fm_wb = fm_wb
            self.rfsic = rfsic
            self.yc_align = yc_align
            self.asym_iq = asym_iq
            self.cfl = cfl
            self.b5_wiener = b5_wiener
            self.osd = osd
            self.cc_mode = cc_mode
            self.auto_squeeze = auto_squeeze
            self.edge_mask = edge_mask

    def status(self):
        with self.lock:
            if self.runtime:
                try:
                    state = json.loads(self.runtime.read_text())
                    age = time.monotonic() - state["updated"]
                    if state.get("version") != 1 or age < 0 or (state.get("phase") in ("starting", "running") and age > 5):
                        raise ValueError("expired")
                    source = state["source"]
                    if source not in SOURCES or state["phase"] not in ("starting", "running", "idle", "error"):
                        raise ValueError("invalid runtime")
                    active = state["phase"] in ("starting", "running")
                    return dict(preference=self.preference, resampler=self.resampler, analog_resampler=self.analog_resampler,
                                ac3_output=self.ac3_output, dts_output=self.dts_output, analog_cx=self.analog_cx,
                                analog_channel=self.analog_channel, lip_sync_ms=self.lip_sync_ms,
                                zoom_mode=self.zoom_mode, zoom_vstart=self.zoom_vstart,
                                cc_mode=self.cc_mode, auto_squeeze=self.auto_squeeze, edge_mask=self.edge_mask,
                                ire0_auto=self.ire0_auto,
                                active_analog_resampler=state.get("analog_resampler") if active and source in ("analog", "ac3") else None,
                                active_resampler=state.get("resampler") if active and source == "digital" else None,
                                selected=source if active else None,
                                switching_available=True, state=state["phase"].capitalize(),
                                active_preference=state["preference"], session=state["session"],
                                rf_source=state.get("rf_source"),
                                last_source=source, fallback=active and state.get("fallback", False),
                                automatic_fallback=state.get("automatic_fallback", False),
                                message=(("" if state.get("rf_source") == "adc" else "Preference applies to the next playback. ") + state["message"]),
                                sources={s:dict(available=None, reason=("Selected decoder; track availability not independently qualified" if active and s==source else "Not monitored")) for s in SOURCES})
                except (OSError, ValueError, KeyError, TypeError):
                    pass
            return dict(preference=self.preference, resampler=self.resampler, analog_resampler=self.analog_resampler, ac3_output=self.ac3_output, dts_output=self.dts_output, analog_cx=self.analog_cx, analog_channel=self.analog_channel, lip_sync_ms=self.lip_sync_ms, zoom_mode=self.zoom_mode, zoom_vstart=self.zoom_vstart, cc_mode=self.cc_mode, auto_squeeze=self.auto_squeeze, edge_mask=self.edge_mask, ire0_auto=self.ire0_auto, active_resampler=None, active_analog_resampler=None, selected=None, switching_available=False,
                        state="Hardware control not connected",
                        message="Preference saved for future audio switching. Current playback is unchanged.",
                        sources={s: dict(available=None, reason="Not monitored") for s in SOURCES})

PAGE = """<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>ld-endgame</title><style>
*{box-sizing:border-box}
:root{color-scheme:dark;--bg:#111820;--panel:#1a2531;--line:#354554;--text:#edf3f6;--muted:#bbcad4;--accent:#98e2d2}
body{background:var(--bg);color:var(--text);font:1rem/1.5 "Segoe UI",Roboto,system-ui,sans-serif;margin:0}
main{max-width:68rem;margin:auto;padding:clamp(1rem,4vw,3rem)}
h1{font-size:clamp(2rem,6vw,3.25rem);letter-spacing:-.045em;line-height:1.05;margin:0 0 1.5rem}
h2{font-size:1.25rem;line-height:1.25;margin:0 0 1rem}
.layout,.side{display:grid;grid-template-columns:minmax(0,1fr);gap:1rem;align-items:start}
section{min-width:0;padding:clamp(1rem,2.5vw,1.5rem);background:var(--panel);border:1px solid var(--line);border-radius:12px}
#playback{border-top:3px solid var(--accent)}
dl,p{margin:0}dl{display:grid;grid-template-columns:auto minmax(0,1fr);gap:.4rem 1rem}
dt,.hint,summary{color:var(--muted)}dd{margin:0;overflow-wrap:anywhere}#state{font-weight:650}
details,.setting{border-top:1px solid var(--line);margin-top:1rem;padding-top:1rem}
summary{cursor:pointer;padding:.45rem 0}details dl{margin-top:.5rem}
label{display:block;font-weight:600;margin-bottom:.4rem}
.control{display:flex;flex-wrap:wrap;align-items:center;gap:.5rem}
.inline-row{display:flex;flex-wrap:wrap;align-items:center;gap:.6rem}
#bwdif-fallbacks{font-variant-numeric:tabular-nums}
button,select,input[type=text]{font:inherit;min-height:44px;max-width:100%;padding:.5rem .75rem;border:1px solid #627687;border-radius:6px}
select,input[type=text]{background:#101a24;color:var(--text);min-width:0}
button{background:var(--accent);color:#122721;font-weight:650;border-color:transparent;cursor:pointer}
.btn-compact{min-height:30px;padding:.15rem .65rem;font-size:.875rem;background:#243444;color:var(--text);border-color:#627687}
.btn-link{display:inline-flex;align-items:center;min-height:30px;padding:.15rem .65rem;font-size:.875rem;font-weight:600;background:#243444;color:var(--accent);border:1px solid #627687;border-radius:6px;text-decoration:none}
.btn-link:hover{background:#2d4053}
.health-actions{display:flex;flex-wrap:wrap;align-items:center;gap:.45rem;margin-top:.65rem;padding-top:.65rem;border-top:1px solid var(--line)}
button:disabled,select:disabled{opacity:.62;cursor:default}
:focus-visible{outline:3px solid var(--accent);outline-offset:3px}
.check{display:flex;align-items:center;gap:.6rem;min-height:44px;cursor:pointer}
input[type=checkbox]{width:1.2rem;height:1.2rem;accent-color:var(--accent)}
.hint,.feedback,#notice{font-size:.9rem;margin-top:.55rem;overflow-wrap:anywhere}
.feedback{color:var(--accent)}.feedback:empty{display:none}
#cpu-grid{display:grid;gap:.6rem}.cpu-row{display:grid;grid-template-columns:3.4rem minmax(0,1fr) 3rem;align-items:center;gap:.6rem}
.cpu-row meter{width:100%;height:1rem}.cpu-row output{text-align:right;font-variant-numeric:tabular-nums}
.preset-head{display:flex;align-items:center;justify-content:space-between;gap:.5rem;margin-bottom:.5rem}
.preset-head label{margin:0}
.preset-tag{font-size:.8rem;font-weight:600;padding:.15rem .55rem;border-radius:999px;background:#243444;color:var(--accent);border:1px solid #3d5569}
.preset-grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:.5rem}
.preset-btn{min-height:40px;padding:.4rem .6rem;font-size:.9rem;font-weight:600;background:#101a24;color:var(--text);border:1px solid #52687a;border-radius:8px;transition:background .15s,border-color .15s}
.preset-btn.active{background:rgba(152,226,210,.18);color:var(--accent);border-color:var(--accent)}
.health-grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:.55rem}
.health-card{padding:.55rem .65rem;background:#131d27;border:1px solid #2b3c4b;border-radius:8px;min-width:0}
.health-lbl{font-size:.76rem;color:var(--muted);line-height:1.2}
.health-val{font-size:.96rem;font-weight:650;font-variant-numeric:tabular-nums;margin-top:.15rem;overflow-wrap:anywhere}
.health-sub{font-size:.75rem;color:var(--accent);margin-top:.1rem;overflow-wrap:anywhere}
.health-sub.warn{color:#f2b866}.health-sub.muted{color:var(--muted)}
.spark-wrap{margin-top:.75rem;padding-top:.7rem;border-top:1px solid var(--line)}
.spark-head{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:.4rem;font-size:.78rem;color:var(--muted);margin-bottom:.35rem}
.spark-legend{display:flex;align-items:center;gap:.7rem}
.dot{display:inline-block;width:.5rem;height:.5rem;border-radius:50%;margin-right:.3rem;vertical-align:middle}
.dot-noise{background:#98e2d2}.dot-rho{background:#f2b866}
#health-spark{display:block;width:100%;height:56px;background:#101a24;border:1px solid #2b3c4b;border-radius:6px}
.vu-grid{display:grid;gap:.55rem}
.vu-row{display:grid;grid-template-columns:2.4rem minmax(0,1fr) 3.8rem;align-items:center;gap:.55rem;font-size:.86rem}
.vu-track{position:relative;height:12px;background:#101a24;border:1px solid #2b3c4b;border-radius:999px;overflow:hidden}
.vu-bar{position:absolute;top:0;left:0;bottom:0;width:0%;background:linear-gradient(90deg,#3bb79a 0%,#98e2d2 68%,#f2b866 86%,#ef6c6c 100%);transition:width .16s linear}
.vu-peak{position:absolute;top:0;bottom:0;width:2px;background:#edf3f6;left:0%;transition:left .16s linear}
.vu-cx{position:absolute;top:0;right:0;bottom:0;width:0%;background:#f2b866;transition:width .16s linear}
.vu-val{text-align:right;font-variant-numeric:tabular-nums;color:var(--muted);font-size:.82rem}
.range-row{display:flex;align-items:center;gap:.6rem;margin-top:.35rem}
.range-row input[type=range]{flex:1 1 auto;accent-color:var(--accent);min-height:36px}
.range-row output{min-width:4.4rem;text-align:right;font-variant-numeric:tabular-nums;font-weight:600;font-size:.9rem}
.audio-meta{display:flex;flex-wrap:wrap;gap:.45rem;margin-top:.65rem;font-size:.8rem;color:var(--muted)}
.audio-pill{padding:.12rem .5rem;border-radius:999px;background:#131d27;border:1px solid #2b3c4b;color:var(--text)}
.audio-pill.ok{border-color:#3b7a6c;color:var(--accent)}
.audio-pill.warn{border-color:#8a6630;color:#f2b866}
@media(min-width:48rem){.layout{grid-template-columns:minmax(0,1.25fr) minmax(0,1fr)}}
@media(max-width:30rem){.control select,.control input[type=text]{flex:1 1 10rem}.setting select{width:100%}}
</style><main><h1>ld-endgame</h1><div class="layout">
<section id="playback"><h2>Playback status</h2>
<dl><dt>Playback</dt><dd id="state">Connecting…</dd>
<dt>RF input</dt><dd id="rf-source">Unknown</dd>
<dt>Selected audio</dt><dd id="selected">Unknown</dd>
<dt>Disc VBI</dt><dd id="vbi">Unknown</dd>
<dt>Deinterlacer</dt><dd id="deint">Unknown</dd>
<dt>BWDIF fallbacks</dt><dd class="inline-row"><span id="bwdif-fallbacks">—</span><button id="reset-bwdif" type="button" class="btn-compact" disabled>Reset</button></dd></dl>
<p id="notice"></p><details><summary>Decoder details</summary><dl><dt>Digital audio</dt><dd id="digital">Unknown</dd>
<dt>Analog audio</dt><dd id="analog">Unknown</dd>
<dt>AC-3 audio</dt><dd id="ac3">Unknown</dd>
<dt>DTS audio</dt><dd id="dts">Unknown</dd></dl></details></section>
<div class="side"><section id="health-section" hidden><h2>Signal health</h2>
<div class="health-grid">
<div class="health-card"><div class="health-lbl">Blanking noise</div><div id="h-noise" class="health-val">—</div><div id="h-noise-sub" class="health-sub muted">Waiting</div></div>
<div class="health-card"><div class="health-lbl">RF dispersion</div><div id="h-rfeq" class="health-val">—</div><div id="h-rfeq-sub" class="health-sub muted">Waiting</div></div>
<div class="health-card"><div class="health-lbl">Y/C alignment</div><div id="h-yc" class="health-val">—</div><div id="h-yc-sub" class="health-sub muted">Waiting</div></div>
<div class="health-card"><div class="health-lbl">RF audio cancel</div><div id="h-rfsic" class="health-val">—</div><div id="h-rfsic-sub" class="health-sub muted">Waiting</div></div>
<div class="health-card" id="h-do-card" hidden><div class="health-lbl">RF dropouts</div><div id="h-do" class="health-val">—</div><div id="h-do-sub" class="health-sub muted">Waiting</div></div>
<div class="health-card" id="h-ped-card" hidden><div class="health-lbl">Black floor · AVI</div><div id="h-ped" class="health-val">—</div><div id="h-ped-sub" class="health-sub muted">Waiting</div></div>
</div>
<div class="spark-wrap"><div class="spark-head"><span class="spark-legend"><span><i class="dot dot-noise"></i>Noise (IRE)</span><span><i class="dot dot-rho"></i>|RF tilt| (dB)</span></span><span id="h-range">60s window</span></div>
<svg id="health-spark" viewBox="0 0 240 52" preserveAspectRatio="none" role="img" aria-label="60-second signal health history">
<line x1="0" y1="10" x2="240" y2="10" stroke="#243444" stroke-width="1"/>
<line x1="0" y1="26" x2="240" y2="26" stroke="#243444" stroke-width="1"/>
<line x1="0" y1="42" x2="240" y2="42" stroke="#243444" stroke-width="1"/>
<polygon id="spark-noise-area" points="" fill="rgba(152,226,210,0.14)"/>
<polyline id="spark-rho" points="" fill="none" stroke="#f2b866" stroke-width="1.5" stroke-dasharray="3 2"/>
<polyline id="spark-noise" points="" fill="none" stroke="#98e2d2" stroke-width="1.8"/>
<circle id="spark-rho-dot" cx="-10" cy="-10" r="2.2" fill="#f2b866"/>
<circle id="spark-noise-dot" cx="-10" cy="-10" r="2.5" fill="#98e2d2"/>
</svg></div>
<div class="health-actions" id="health-report-bar" hidden>
<a id="dl-health-json" class="btn-link" href="/api/disc-health/report.json" download="ld-endgame-disc-health.json">JSON report</a>
<a id="dl-health-csv" class="btn-link" href="/api/disc-health/report.csv" download="ld-endgame-disc-health.csv">CSV log</a>
<button type="button" id="reset-health" class="btn-compact" disabled>Reset log</button>
<span id="health-log-meta" class="hint" style="margin:0"></span>
</div></section>
<section id="audio-health-section" hidden><h2>Audio health &amp; levels</h2>
<div class="vu-grid" id="vu-meters">
<div class="vu-row"><span>L</span><div class="vu-track"><div id="vu-l-bar" class="vu-bar"></div><div id="vu-l-pk" class="vu-peak"></div></div><span id="vu-l-val" class="vu-val">—</span></div>
<div class="vu-row"><span>R</span><div class="vu-track"><div id="vu-r-bar" class="vu-bar"></div><div id="vu-r-pk" class="vu-peak"></div></div><span id="vu-r-val" class="vu-val">—</span></div>
<div class="vu-row" id="vu-cx-row" hidden><span>CX</span><div class="vu-track"><div id="vu-cx-bar" class="vu-cx"></div></div><span id="vu-cx-val" class="vu-val">0.0 dB</span></div>
</div>
<div class="audio-meta"><span id="ah-codec" class="audio-pill">Waiting</span><span id="ah-lock" class="audio-pill">—</span><span id="ah-err" class="audio-pill">0 err</span></div></section>
<section><h2>HPS CPU usage</h2><div id="cpu-grid">Waiting for a reading</div></section></div>
<div class="side"><section id="osd-section" hidden><h2>On-screen display</h2>
<label class="check"><input type="checkbox" id="video-osd" disabled>Show HDMI status overlay</label>
<p id="osd-status" class="feedback" role="status"></p>
<div class="setting" id="cc-setting" hidden><label for="video-cc">Closed captions (Line 21 CEA-608)</label>
<select id="video-cc" disabled><option value="off">Off</option><option value="cc1">CC1 (Primary)</option>
<option value="cc2">CC2 (Secondary)</option><option value="cc3">CC3 (Field 2)</option><option value="cc4">CC4 (Field 2)</option></select>
<p id="cc-status" class="feedback" role="status"></p></div></section>
<section id="dnr-section" hidden><h2>Picture cleanup</h2>
<div id="preset-wrap"><div class="preset-head"><label>Quick preset</label><span id="preset-active" class="preset-tag">Custom</span></div>
<div class="preset-grid" role="group" aria-label="Picture presets">
<button type="button" id="preset-default" class="preset-btn" data-preset="default" aria-pressed="false" disabled>Default</button>
<button type="button" id="preset-noisy_clv" class="preset-btn" data-preset="noisy_clv" aria-pressed="false" disabled>Noisy CLV</button>
<button type="button" id="preset-animation" class="preset-btn" data-preset="animation" aria-pressed="false" disabled>Animation</button>
<button type="button" id="preset-raw" class="preset-btn" data-preset="raw" aria-pressed="false" disabled>Pure Raw</button>
</div><p id="preset-status" class="feedback" role="status"></p></div>
<div class="setting"><label for="dnr-y">Luma NR (Y)</label>
<select id="dnr-y" disabled><option value="0">Off</option><option value="1">Low</option>
<option value="2">Medium</option><option value="3">High</option></select></div>
<div class="setting"><label for="dnr-c">Chroma NR (C-NR)</label>
<select id="dnr-c" disabled><option value="0">Off</option><option value="1">Low</option>
<option value="2">Medium</option><option value="3">High</option></select></div>
<div class="setting" id="cti-setting" hidden><label for="dnr-cti">Chroma Edge (CTI)</label>
<select id="dnr-cti" disabled><option value="0">Off</option><option value="1">Low</option>
<option value="2">Medium</option><option value="3">High</option></select>
<p id="cti-status" class="feedback" role="status"></p></div>
<div class="setting"><label for="dnr-dehalo">De-Halo (edge ringing)</label>
<select id="dnr-dehalo" disabled><option value="0">Off</option><option value="1">Low</option>
<option value="2">Medium</option><option value="3">High</option></select></div>
<div class="setting"><label for="dnr-rf-mtf">RF MTF profile</label>
<select id="dnr-rf-mtf" disabled><option value="0">Balanced (Default)</option><option value="1">Outer CLV</option></select></div>
<div class="setting" id="rf-eq-setting" hidden><label for="dnr-rf-eq">RF dispersion EQ (burst 3-tone)</label>
<select id="dnr-rf-eq" disabled><option value="off">Off (Bypass)</option><option value="auto">Auto (7-tap blind EQ)</option></select>
<p id="rf-eq-status" class="feedback" role="status"></p></div>
<div class="setting" id="fm-wb-setting" hidden><label for="dnr-fm-wb">Post-FM luma bandwidth</label>
<select id="dnr-fm-wb" disabled><option value="0">Standard (4.6 MHz)</option><option value="1">Wideband (5.4 MHz · 430 TVL)</option></select>
<p id="fm-wb-status" class="feedback" role="status"></p></div>
<div class="setting" id="phase2-setting" hidden><label>Advanced PQ (v1.1)</label>
<label class="check"><input type="checkbox" id="p2-rfsic" disabled>RF audio sideband canceller</label>
<label class="check"><input type="checkbox" id="p2-yc-align" disabled>Auto Y/C sub-pixel align</label>
<label class="check"><input type="checkbox" id="p2-asym-iq" disabled>Wide-I / Narrow-Q chroma</label>
<label class="check"><input type="checkbox" id="p2-cfl" disabled>Chroma-from-Luma edge sharpen</label>
<label class="check"><input type="checkbox" id="p2-b5-wiener" disabled>Adaptive FM Luma DNR</label>
<p id="phase2-status" class="feedback" role="status"></p></div>
<div class="setting"><label for="dnr-ire0">Black level (NTSC setup)</label>
<select id="dnr-ire0" disabled><option value="auto">Auto (Pedestal detect)</option><option value="0">7.5 IRE (US NTSC, Default)</option><option value="1">0 IRE (Japan NTSC-J)</option></select>
<p id="ire0-status" class="feedback" role="status"></p></div>
<p id="dnr-status" class="feedback" role="status"></p></section>
<section id="correction-section" hidden><h2>RF picture correction</h2>
<label class="check"><input type="checkbox" id="rf-correction" disabled>Reduce edge halos</label>
<p id="correction-status" class="feedback" role="status"></p></section>
<section id="video-section" hidden><h2>HDMI output</h2>
<label for="video-rate">Frame rate</label><select id="video-rate">
<option value="0">23.976p · Film IVTC</option><option value="1">59.94p · Field rate</option></select>
<p id="video-status" class="feedback" role="status"></p>
<div class="setting" id="zoom-setting" hidden><label for="video-zoom">Aspect / Zoom (10-bit Lanczos-2)</label>
<select id="video-zoom" disabled><option value="0">4:3 Normal (Pillarboxed)</option>
<option value="1">16:9 Letterbox Zoom (Widescreen)</option>
<option value="2">16:9 Squeeze LD (Anamorphic)</option></select>
<div id="zoom-pan-wrap" hidden><label for="zoom-vshift" style="margin-top:.65rem">Vertical subtitle pan</label>
<div class="range-row"><input type="range" id="zoom-vshift" min="-60" max="60" step="2" value="0" disabled>
<output id="zoom-vshift-val">0 ln</output><button type="button" id="zoom-vshift-reset" class="btn-compact" disabled>Center</button></div></div>
<p id="zoom-status" class="feedback" role="status"></p>
<div id="wss-wrap" hidden style="margin-top:.5rem"><label class="check"><input type="checkbox" id="video-auto-squeeze" disabled>Auto-detect 16:9 Squeeze LD (Line 20 WSS)</label>
<p id="wss-status" class="feedback" role="status"></p></div></div>
<div class="setting" id="edge-mask-setting" hidden><label for="video-edge-mask">Overscan edge mask (clean blanking crop)</label>
<select id="video-edge-mask" disabled><option value="0">Off (Full raster)</option><option value="1">Subtle (6V / 8H px)</option>
<option value="2">Standard (12V / 16H px)</option><option value="3">Wide (18V / 24H px)</option></select>
<p id="edge-mask-status" class="feedback" role="status"></p></div></section></div>
<div class="side"><section><h2>Audio settings</h2><form id="form"><label for="preference">Preferred audio source</label>
<div class="control"><select id="preference" disabled><option value="auto">Auto (AC-3 / DTS / Digital / Analog)</option><option value="digital">Digital (auto DTS/Analog)</option><option value="analog">Analog</option><option value="ac3">AC-3 (Dolby Digital)</option><option value="dts">DTS (5.1 Digital)</option></select>
<button id="save" disabled>Save source</button></div>
<p class="hint">Applies during live ADC playback or when the next RF replay starts.</p>
<p id="source-feedback" class="feedback" role="status"></p></form>
<div class="setting"><label for="ac3-output">AC-3 HDMI output</label>
<select id="ac3-output" disabled><option value="stereo">2.0 Stereo PCM (44.1 kHz, TV-safe)</option>
<option value="bitstream">5.1 Bitstream (48 kHz IEC 61937, AVR)</option></select>
<p id="ac3-output-status" class="feedback" role="status"></p></div>
<div class="setting"><label for="dts-output">DTS HDMI output</label>
<select id="dts-output" disabled><option value="stereo">2.0 Stereo PCM (44.1 kHz, TV-safe)</option>
<option value="bitstream">5.1 Bitstream (44.1 kHz IEC 61937, AVR)</option></select>
<p id="dts-output-status" class="feedback" role="status"></p></div>
<div class="setting"><label for="analog-cx">Analog CX noise reduction</label>
<select id="analog-cx" disabled><option value="auto">Auto (VBI flag, default)</option>
<option value="on">On (14 dB CX expander)</option><option value="off">Off</option></select>
<p id="analog-cx-status" class="feedback" role="status"></p></div>
<div class="setting"><label for="analog-channel">Analog audio channel</label>
<select id="analog-channel" disabled><option value="stereo">Stereo (Ch 1 + Ch 2)</option>
<option value="left">Left only (Ch 1 / Dual-Mono)</option>
<option value="right">Right only (Ch 2 / Commentary)</option></select>
<p id="analog-channel-status" class="feedback" role="status"></p></div>
<div class="setting"><label for="lip-sync">Audio lip-sync delay</label>
<div class="range-row"><input type="range" id="lip-sync" min="-40" max="150" step="5" value="0" disabled>
<output id="lip-sync-val">0 ms</output><button type="button" id="lip-sync-reset" class="btn-compact" disabled>0 ms</button></div>
<p id="lip-sync-status" class="feedback" role="status"></p></div>
<div class="setting"><label for="resampler">Digital audio resampler</label>
<select id="resampler" disabled><option value="best">Best sinc (default)</option>
<option value="medium">Medium sinc</option><option value="cubic">Cubic</option></select>
<p id="resampler-status" class="feedback" role="status"></p></div>
<div class="setting"><label for="analog-resampler">Analog audio resampler</label>
<select id="analog-resampler" disabled><option value="best">Best sinc (64 taps, default)</option>
<option value="medium">Medium sinc (32 taps)</option><option value="cubic">Cubic</option></select>
<p id="analog-resampler-status" class="feedback" role="status"></p></div>
<p class="hint">Resamplers save automatically. Changing the active live ADC resampler restarts that decoder.</p></section>
<section id="ethadc-section" hidden><h2>ETHADC stream</h2>
<form id="ethadc-form"><label class="check"><input type="checkbox" id="ethadc-enable">Enable live RF streaming</label>
<label for="ethadc-ip">Receiver IPv4 address</label>
<div class="control"><input id="ethadc-ip" type="text" spellcheck="false" autocomplete="off" placeholder="192.168.1.100">
<button id="ethadc-save" disabled>Apply</button></div></form>
<p id="ethadc-status" class="feedback" role="status"></p><p class="hint">Live ADC RF uses UDP port 5000.</p></section></div></div></main>
<script src="/app.js"></script></html>"""
JS = """let token, sourceDirty=false, savingSource=false, refreshVersion=0;
const el=id=>document.getElementById(id);
let ethadcDirty=false, ethadcBusy=false, ethadcVersion=0, ethadcError='';
const streamState={running:'Sending RF',start:'Starting', 'auto-restart':'Retrying',failed:'Sender failed',dead:'Stopped'};
function displayStream(s){
  el('ethadc-section').hidden=false;
  if(!ethadcDirty){el('ethadc-enable').checked=s.enabled;el('ethadc-ip').value=s.receiver;}
  el('ethadc-save').disabled=ethadcBusy||!token;
  const state=streamState[s.state]||s.state;
  el('ethadc-status').textContent=ethadcError||(s.enabled?state+' to '+s.receiver+':5000':(s.state==='dead'?'Off':state));
}
el('ethadc-form').addEventListener('input',()=>{ethadcDirty=true;ethadcError='';});
async function pollStream(){
  const version=ethadcVersion;
  try{if(!ethadcBusy){const r=await fetch('/api/ethadc',{cache:'no-store'});
    if(r.status===404)return;
    if(!r.ok)throw Error();
    const s=await r.json();if(version===ethadcVersion&&!ethadcBusy)displayStream(s);}}
  catch(e){if(version===ethadcVersion)el('ethadc-status').textContent='Sender status unavailable';}
  setTimeout(pollStream,2500);
}
el('ethadc-form').addEventListener('submit',async e=>{
  e.preventDefault();ethadcBusy=true;ethadcVersion++;ethadcError='';
  const fields=[el('ethadc-enable'),el('ethadc-ip'),el('ethadc-save')];
  fields.forEach(f=>f.disabled=true);
  try{const r=await fetch('/api/ethadc',{method:'POST',headers:{'Content-Type':'application/json','X-Endgame-Token':token},
    body:JSON.stringify({enabled:el('ethadc-enable').checked,receiver:el('ethadc-ip').value.trim()})});
    const s=await r.json();if(!r.ok)throw Error(s.error||'Could not apply stream settings');
    ethadcDirty=false;displayStream(s);}
  catch(e){ethadcError=e.message;el('ethadc-status').textContent=ethadcError;}
  finally{ethadcBusy=false;fields.forEach(f=>f.disabled=false);el('ethadc-save').disabled=!token;}
});
let correctionBusy=false, correctionRevision=0;
function showCorrection(state){
  el('correction-section').hidden=!state;
  const box=el('rf-correction');
  box.disabled=!state||!token||correctionBusy;
  if(!state)return;
  box.checked=Boolean(state.requested);
  el('correction-status').textContent=state.requested!==state.applied?'Switching at the next field boundary…':state.applied?'On':'Off';
}
el('rf-correction').addEventListener('change',async()=>{
  const box=el('rf-correction');
  correctionRevision++;correctionBusy=true;box.disabled=true;
  try{
    const r=await fetch('/api/rf-correction',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({enabled:box.checked})});
    if(!r.ok)throw Error();
    showCorrection(await r.json());
  }catch(e){box.checked=!box.checked;el('correction-status').textContent='Could not apply RF correction.';}
  finally{correctionRevision++;correctionBusy=false;box.disabled=!token;}
});
let dnrBusy=false, dnrRevision=0, lastIre0Auto=false, lastHealth=null;
let lastDnr=null, lastCti=null, lastRfEq=null, lastFmWb=null, lastPhase2=null;
let presetBusy=false;
const PRESETS={
  default:{label:'Default',dnr_y:1,dnr_c:2,dehalo:3,cti:2,rf_mtf:0,rf_eq:'auto',fm_wb:1,rfsic:1,yc_align:1,asym_iq:1,cfl:1,b5_wiener:1},
  noisy_clv:{label:'Noisy CLV',dnr_y:2,dnr_c:3,dehalo:3,cti:2,rf_mtf:1,rf_eq:'auto',fm_wb:0,rfsic:1,yc_align:1,asym_iq:1,cfl:1,b5_wiener:1},
  animation:{label:'Animation',dnr_y:1,dnr_c:2,dehalo:2,cti:3,rf_mtf:0,rf_eq:'auto',fm_wb:1,rfsic:1,yc_align:1,asym_iq:1,cfl:1,b5_wiener:1},
  raw:{label:'Pure Raw',dnr_y:0,dnr_c:0,dehalo:0,cti:0,rf_mtf:0,rf_eq:'off',fm_wb:1,rfsic:0,yc_align:0,asym_iq:0,cfl:0,b5_wiener:0}
};
const presetIds=['preset-default','preset-noisy_clv','preset-animation','preset-raw'];
function updatePresetHighlight(){
  const enabled=Boolean(lastDnr)&&Boolean(token)&&!presetBusy&&!dnrBusy&&!ctiBusy&&!rfEqBusy&&!fmWbBusy&&!p2Busy;
  let matched=null;
  if(lastDnr){
    for(const [k,p] of Object.entries(PRESETS)){
      if(lastDnr.y_requested!==p.dnr_y||lastDnr.c_requested!==p.dnr_c||(lastDnr.dehalo_requested||0)!==p.dehalo||(lastDnr.rf_mtf_requested||0)!==p.rf_mtf)continue;
      if(lastCti&&lastCti.requested!==p.cti)continue;
      if(lastRfEq&&(lastRfEq.mode||'off')!==p.rf_eq)continue;
      if(lastFmWb&&lastFmWb.requested!==p.fm_wb)continue;
      if(lastPhase2&&(lastPhase2.rfsic!==p.rfsic||lastPhase2.yc_align!==p.yc_align||lastPhase2.asym_iq!==p.asym_iq||lastPhase2.cfl!==p.cfl||lastPhase2.b5_wiener!==p.b5_wiener))continue;
      matched=k;break;
    }
  }
  for(const id of presetIds){
    const btn=el(id), key=btn.dataset.preset, on=key===matched;
    btn.disabled=!enabled;
    btn.classList.toggle('active',on);
    btn.setAttribute('aria-pressed',on?'true':'false');
  }
  el('preset-active').textContent=matched?PRESETS[matched].label:'Custom';
}
async function applyPreset(name){
  presetBusy=true;dnrRevision++;ctiRevision++;rfEqRevision++;fmWbRevision++;p2Revision++;
  updatePresetHighlight();
  el('preset-status').textContent='Applying '+PRESETS[name].label+'…';
  let res=null;
  try{
    const r=await fetch('/api/video-preset',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({preset:name})});
    if(!r.ok)throw Error();
    res=await r.json();
    el('preset-status').textContent=PRESETS[name].label+' preset applied.';
  }catch(e){el('preset-status').textContent='Could not apply picture preset.';}
  finally{
    presetBusy=false;dnrRevision++;ctiRevision++;rfEqRevision++;fmWbRevision++;p2Revision++;
    if(res){
      if(res.video_dnr)lastDnr=res.video_dnr;
      if(res.video_cti)lastCti=res.video_cti;
      if(res.video_rf_eq)lastRfEq=res.video_rf_eq;
      if(res.video_fm_wb)lastFmWb=res.video_fm_wb;
      if(res.video_phase2)lastPhase2=res.video_phase2;
    }
    showDnr(lastDnr);showCti(lastCti);showRfEq(lastRfEq);showFmWb(lastFmWb);showPhase2(lastPhase2);
  }
}
for(const id of presetIds)el(id).addEventListener('click',()=>applyPreset(el(id).dataset.preset));
function updateIre0Status(){
  const st=el('ire0-status');
  if(!st||!lastDnr)return;
  const ireApp=lastDnr.ire0_applied||0;
  const floor=(lastHealth&&lastHealth.ped_valid)?`floor ${lastHealth.ped_min_ire.toFixed(2)} IRE`:'waiting for dark frame';
  if(lastIre0Auto){
    st.textContent=`Auto → ${ireApp?'0 IRE (Japan NTSC-J)':'7.5 IRE (US NTSC)'} · ${floor}`;
  }else{
    st.textContent=`${ireApp?'0 IRE (Japan NTSC-J)':'7.5 IRE (US NTSC)'}`+(lastHealth&&lastHealth.ped_valid?` · ${floor}`:'');
  }
}
function showDnr(state, ire0Auto){
  lastDnr=state;
  if(ire0Auto!==undefined)lastIre0Auto=Boolean(ire0Auto);
  el('dnr-section').hidden=!state;
  const sy=el('dnr-y'), sc=el('dnr-c'), sd=el('dnr-dehalo'), sm=el('dnr-rf-mtf'), si=el('dnr-ire0');
  sy.disabled=!state||!token||dnrBusy||presetBusy;
  sc.disabled=!state||!token||dnrBusy||presetBusy;
  sd.disabled=!state||!token||dnrBusy||presetBusy;
  sm.disabled=!state||!token||dnrBusy||presetBusy;
  si.disabled=!state||!token||dnrBusy||presetBusy;
  if(!state){updatePresetHighlight();return;}
  sy.value=String(state.y_requested);
  sc.value=String(state.c_requested);
  sd.value=String(state.dehalo_requested||0);
  sm.value=String(state.rf_mtf_requested||0);
  si.value=lastIre0Auto?'auto':String(state.ire0_requested||0);
  const dhReq=state.dehalo_requested||0, dhApp=state.dehalo_applied||0;
  const mtfReq=state.rf_mtf_requested||0, mtfApp=state.rf_mtf_applied||0;
  const ireReq=state.ire0_requested||0, ireApp=state.ire0_applied||0;
  const pending=state.y_requested!==state.y_applied||state.c_requested!==state.c_applied||dhReq!==dhApp||mtfReq!==mtfApp||ireReq!==ireApp;
  const active=state.y_applied!==0||state.c_applied!==0||dhApp!==0||mtfApp!==0||ireApp!==0;
  el('dnr-status').textContent=pending?'Switching at the next field boundary…':active?'Active':'Off';
  updateIre0Status();
  updatePresetHighlight();
}
async function applyDnr(){
  const sy=el('dnr-y'), sc=el('dnr-c'), sd=el('dnr-dehalo'), sm=el('dnr-rf-mtf'), si=el('dnr-ire0');
  dnrRevision++;dnrBusy=true;el('preset-status').textContent='';sy.disabled=true;sc.disabled=true;sd.disabled=true;sm.disabled=true;si.disabled=true;
  try{
    const wantAuto=si.value==='auto';
    const payload={y_mode:Number(sy.value),c_mode:Number(sc.value),dehalo_mode:Number(sd.value),rf_mtf_mode:Number(sm.value)};
    if(!wantAuto)payload.ire0_mode=Number(si.value);
    if(wantAuto && !lastIre0Auto){
      const ra=await fetch('/api/video-ire0-auto',{method:'POST',
        headers:{'Content-Type':'application/json','X-Endgame-Token':token},
        body:JSON.stringify({enabled:true})});
      if(!ra.ok)throw Error();
      lastIre0Auto=true;
    }
    const r=await fetch('/api/video-dnr',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify(payload)});
    if(!r.ok)throw Error();
    showDnr(await r.json(),wantAuto);
  }catch(e){el('dnr-status').textContent='Could not apply picture cleanup.';}
  finally{dnrRevision++;dnrBusy=false;sy.disabled=!token;sc.disabled=!token;sd.disabled=!token;sm.disabled=!token;si.disabled=!token;updatePresetHighlight();}
}
el('dnr-y').addEventListener('change',applyDnr);
el('dnr-c').addEventListener('change',applyDnr);
el('dnr-dehalo').addEventListener('change',applyDnr);
el('dnr-rf-mtf').addEventListener('change',applyDnr);
el('dnr-ire0').addEventListener('change',applyDnr);
let ctiBusy=false, ctiRevision=0;
function showCti(state){
  lastCti=state;
  el('cti-setting').hidden=!state;
  const sel=el('dnr-cti');
  sel.disabled=!state||!token||ctiBusy||presetBusy;
  if(!state){updatePresetHighlight();return;}
  sel.value=String(state.requested);
  if(lastPhase2&&lastPhase2.cfl){
    const cflLbl=['Max (independent)','Low','Medium','High'][state.requested]||'Active';
    el('cti-status').textContent=state.requested!==state.applied?'Switching at the next field boundary…':'CfL '+cflLbl;
  }else{
    el('cti-status').textContent=state.requested!==state.applied?'Switching at the next field boundary…':state.applied!==0?'Active':'Off';
  }
  updatePresetHighlight();
}
el('dnr-cti').addEventListener('change',async()=>{
  const sel=el('dnr-cti');
  ctiRevision++;ctiBusy=true;el('preset-status').textContent='';sel.disabled=true;
  try{
    const r=await fetch('/api/video-cti',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({cti_mode:Number(sel.value)})});
    if(!r.ok)throw Error();
    showCti(await r.json());
  }catch(e){el('cti-status').textContent='Could not apply chroma edge setting.';}
  finally{ctiRevision++;ctiBusy=false;sel.disabled=!token;updatePresetHighlight();}
});
let rfEqBusy=false, rfEqRevision=0;
function showRfEq(state){
  lastRfEq=state;
  el('rf-eq-setting').hidden=!state;
  const sel=el('dnr-rf-eq');
  sel.disabled=!state||!token||rfEqBusy||presetBusy;
  if(!state){updatePresetHighlight();return;}
  sel.value=state.mode||'off';
  const tel=state.valid?` · ${state.rho_db.toFixed(1)} dB / ${state.dphi_deg.toFixed(1)}°`:' · Waiting for color burst';
  if(state.mode==='auto'){
    el('rf-eq-status').textContent=(state.applied?'Auto locked':'Auto active')+tel;
  }else{
    el('rf-eq-status').textContent='Bypass'+tel;
  }
  updatePresetHighlight();
}
el('dnr-rf-eq').addEventListener('change',async()=>{
  const sel=el('dnr-rf-eq');
  rfEqRevision++;rfEqBusy=true;el('preset-status').textContent='';sel.disabled=true;
  try{
    const r=await fetch('/api/video-rf-eq',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({mode:sel.value})});
    if(!r.ok)throw Error();
    showRfEq(await r.json());
  }catch(e){el('rf-eq-status').textContent='Could not apply RF dispersion EQ.';}
  finally{rfEqRevision++;rfEqBusy=false;sel.disabled=!token;updatePresetHighlight();}
});
let fmWbBusy=false, fmWbRevision=0;
function showFmWb(state){
  lastFmWb=state;
  el('fm-wb-setting').hidden=!state;
  const sel=el('dnr-fm-wb');
  sel.disabled=!state||!token||fmWbBusy||presetBusy;
  if(!state){updatePresetHighlight();return;}
  sel.value=String(state.requested);
  el('fm-wb-status').textContent=state.requested!==state.applied?'Switching…':state.applied?'5.4 MHz Wideband active':'4.6 MHz Standard';
  updatePresetHighlight();
}
el('dnr-fm-wb').addEventListener('change',async()=>{
  const sel=el('dnr-fm-wb');
  fmWbRevision++;fmWbBusy=true;el('preset-status').textContent='';sel.disabled=true;
  try{
    const r=await fetch('/api/video-fm-wb',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({fm_wb_mode:Number(sel.value)})});
    if(!r.ok)throw Error();
    showFmWb(await r.json());
  }catch(e){el('fm-wb-status').textContent='Could not apply FM bandwidth setting.';}
  finally{fmWbRevision++;fmWbBusy=false;sel.disabled=!token;updatePresetHighlight();}
});
let p2Busy=false, p2Revision=0;
const p2Ids=['p2-rfsic','p2-yc-align','p2-asym-iq','p2-cfl','p2-b5-wiener'];
function showPhase2(state){
  lastPhase2=state;
  el('phase2-setting').hidden=!state;
  for(const id of p2Ids)el(id).disabled=!state||!token||p2Busy||presetBusy;
  if(!state){updatePresetHighlight();return;}
  el('p2-rfsic').checked=Boolean(state.rfsic);
  el('p2-yc-align').checked=Boolean(state.yc_align);
  el('p2-asym-iq').checked=Boolean(state.asym_iq);
  el('p2-cfl').checked=Boolean(state.cfl);
  el('p2-b5-wiener').checked=Boolean(state.b5_wiener);
  const ycSign=state.yc_shift_px>=0?'+':'';
  const ycStr=`Y/C ${ycSign}${state.yc_shift_px.toFixed(2)} px${state.yc_locked?' (locked)':''}`;
  const b5Str=`Noise floor ${state.b5_noise_ire.toFixed(2)} IRE (s=${state.b5_slope})`;
  const carr=(state.carr_l_ok?'L':'')+(state.carr_l_ok&&state.carr_r_ok?'+':'')+(state.carr_r_ok?'R':'');
  const sicStr=state.rfsic?(state.lms_locked?`RF-SIC locked (${carr||'—'})`:state.rfsic_active?`RF-SIC training (${carr||'—'})`:'RF-SIC waiting'):'RF-SIC off';
  el('phase2-status').textContent=`${ycStr} · ${b5Str} · ${sicStr}`;
  if(lastCti)showCti(lastCti);
  updatePresetHighlight();
}
async function applyPhase2(){
  p2Revision++;p2Busy=true;el('preset-status').textContent='';for(const id of p2Ids)el(id).disabled=true;
  try{
    const r=await fetch('/api/video-phase2',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({
        rfsic:el('p2-rfsic').checked?1:0,
        yc_align:el('p2-yc-align').checked?1:0,
        asym_iq:el('p2-asym-iq').checked?1:0,
        cfl:el('p2-cfl').checked?1:0,
        b5_wiener:el('p2-b5-wiener').checked?1:0
      })});
    if(!r.ok)throw Error();
    showPhase2(await r.json());
  }catch(e){el('phase2-status').textContent='Could not apply Advanced PQ settings.';}
  finally{p2Revision++;p2Busy=false;for(const id of p2Ids)el(id).disabled=!token;updatePresetHighlight();}
}
for(const id of p2Ids)el(id).addEventListener('change',applyPhase2);
const healthHist=[];
function drawSparkline(){
  const W=240, H=52, pad=5, n=healthHist.length;
  const peakNoise=Math.max(0,...healthHist.map(h=>h.noise??0));
  const peakRho=Math.max(0,...healthHist.map(h=>h.rho??0));
  const maxNoise=Math.max(2.0,Math.ceil(peakNoise*1.3*2)/2);
  const maxRho=Math.max(18.0,Math.ceil(peakRho*1.2/2)*2);
  const xAt=i=>n<=1?W-pad:pad+(i/(n-1))*(W-2*pad);
  const yAt=(v,mx)=>H-pad-(Math.min(Math.max(v,0),mx)/mx)*(H-2*pad);
  const nPts=[], rPts=[];
  for(let i=0;i<n;i++){
    const x=xAt(i);
    if(healthHist[i].noise!==null)nPts.push([x,yAt(healthHist[i].noise,maxNoise)]);
    if(healthHist[i].rho!==null)rPts.push([x,yAt(healthHist[i].rho,maxRho)]);
  }
  const fmt=pts=>pts.map(p=>p[0].toFixed(1)+','+p[1].toFixed(1)).join(' ');
  const nPoly=el('spark-noise'), nArea=el('spark-noise-area'), nDot=el('spark-noise-dot');
  const rPoly=el('spark-rho'), rDot=el('spark-rho-dot');
  if(nPts.length>=2){
    nPoly.setAttribute('points',fmt(nPts));
    nArea.setAttribute('points',`${nPts[0][0].toFixed(1)},${(H-pad).toFixed(1)} ${fmt(nPts)} ${nPts[nPts.length-1][0].toFixed(1)},${(H-pad).toFixed(1)}`);
  }else if(nPts.length===1){
    const y=nPts[0][1].toFixed(1);
    nPoly.setAttribute('points',`${pad},${y} ${W-pad},${y}`);
    nArea.setAttribute('points',`${pad},${H-pad} ${pad},${y} ${W-pad},${y} ${W-pad},${H-pad}`);
  }else{nPoly.setAttribute('points','');nArea.setAttribute('points','');}
  if(nPts.length){const last=nPts[nPts.length-1];nDot.setAttribute('cx',last[0].toFixed(1));nDot.setAttribute('cy',last[1].toFixed(1));}
  else{nDot.setAttribute('cx','-10');nDot.setAttribute('cy','-10');}
  if(rPts.length>=2){rPoly.setAttribute('points',fmt(rPts));}
  else if(rPts.length===1){const y=rPts[0][1].toFixed(1);rPoly.setAttribute('points',`${pad},${y} ${W-pad},${y}`);}
  else{rPoly.setAttribute('points','');}
  if(rPts.length){const last=rPts[rPts.length-1];rDot.setAttribute('cx',last[0].toFixed(1));rDot.setAttribute('cy',last[1].toFixed(1));}
  else{rDot.setAttribute('cx','-10');rDot.setAttribute('cy','-10');}
  el('h-range').textContent=`0–${maxNoise.toFixed(1)} IRE · 0–${maxRho.toFixed(0)} dB`;
}
function showSignalHealth(s){
  const eq=s.video_rf_eq, p2=s.video_phase2, vh=s.video_health, dh=s.disc_health;
  lastHealth=vh||null;
  el('health-section').hidden=!eq&&!p2&&!vh;
  if(!eq&&!p2&&!vh)return;
  const nVal=el('h-noise'), nSub=el('h-noise-sub');
  if(p2){
    const yOn=Boolean(s.video_dnr&&s.video_dnr.y_requested!==0);
    nVal.textContent=`${p2.b5_noise_ire.toFixed(2)} IRE`;
    nSub.textContent=!yOn?'Measured · Luma NR off':p2.b5_wiener?`Adaptive DNR · slope ${p2.b5_slope}`:'Fixed-floor Luma DNR';
    nSub.className='health-sub'+(p2.b5_noise_ire>2.5?' warn':(yOn&&p2.b5_wiener)?'':' muted');
  }else{nVal.textContent='—';nSub.textContent='Unavailable';nSub.className='health-sub muted';}
  const eVal=el('h-rfeq'), eSub=el('h-rfeq-sub');
  if(eq&&eq.valid){
    eVal.textContent=`${eq.rho_db.toFixed(1)} dB · ${eq.dphi_deg.toFixed(1)}°`;
    eSub.textContent=eq.mode==='auto'?(eq.applied?`Auto locked (${Math.round(eq.coherence*100)}% coh)`:'Auto tracking'):'Bypass';
    eSub.className='health-sub'+(eq.mode==='auto'?(eq.applied?'':' warn'):' muted');
  }else if(eq){
    eVal.textContent='No burst';
    eSub.textContent=eq.mode==='auto'?'Waiting for color burst':'Bypass';
    eSub.className='health-sub muted';
  }else{eVal.textContent='—';eSub.textContent='Unavailable';eSub.className='health-sub muted';}
  const yVal=el('h-yc'), ySub=el('h-yc-sub');
  if(p2){
    const sg=p2.yc_shift_px>=0?'+':'';
    yVal.textContent=`${sg}${p2.yc_shift_px.toFixed(2)} px`;
    ySub.textContent=!p2.yc_align?'Bypass':p2.yc_locked?'Locked':'Tracking';
    ySub.className='health-sub'+(!p2.yc_align?' muted':p2.yc_locked?'':' warn');
  }else{yVal.textContent='—';ySub.textContent='Unavailable';ySub.className='health-sub muted';}
  const rVal=el('h-rfsic'), rSub=el('h-rfsic-sub');
  if(p2){
    const carr=(p2.carr_l_ok?'L':'')+(p2.carr_l_ok&&p2.carr_r_ok?'+':'')+(p2.carr_r_ok?'R':'');
    if(!p2.rfsic){rVal.textContent='Off';rSub.textContent='Bypass';rSub.className='health-sub muted';}
    else if(p2.lms_locked){rVal.textContent=`Locked (${carr||'—'})`;rSub.textContent=`L ${p2.wl_mag_ire.toFixed(1)} · R ${p2.wr_mag_ire.toFixed(1)} IRE`;rSub.className='health-sub';}
    else if(p2.rfsic_active){rVal.textContent=`Training (${carr||'—'})`;rSub.textContent='Converging';rSub.className='health-sub warn';}
    else{rVal.textContent='Waiting';rSub.textContent='No FM carriers';rSub.className='health-sub muted';}
  }else{rVal.textContent='—';rSub.textContent='Unavailable';rSub.className='health-sub muted';}
  healthHist.push({noise:p2?p2.b5_noise_ire:null,rho:(eq&&eq.valid)?Math.abs(eq.rho_db):null});
  if(healthHist.length>30)healthHist.shift();
  drawSparkline();
  const doCard=el('h-do-card'), pedCard=el('h-ped-card'), repBar=el('health-report-bar');
  if(vh||dh){
    doCard.hidden=false;
    const dVal=el('h-do'), dSub=el('h-do-sub');
    if(dh&&dh.samples>0){
      dVal.textContent=`${dh.dropouts_per_sec.toFixed(1)}/s · ${dh.total_dropouts} total`;
      const sev=vh?vh.do_sev:dh.dropout_severity;
      dSub.textContent=`${dh.grade} · peak ${dh.peak_dropouts_per_sec.toFixed(1)}/s · sev ${sev}/15`;
      dSub.className='health-sub'+(dh.dropouts_per_sec>10||sev>=4?' warn':'');
    }else if(vh){
      dVal.textContent=`${vh.do_runs} runs`;
      dSub.textContent=`Severity ${vh.do_sev}/15`;
      dSub.className='health-sub muted';
    }
  }else{doCard.hidden=true;}
  if(vh){
    pedCard.hidden=false;
    const pVal=el('h-ped'), pSub=el('h-ped-sub');
    pVal.textContent=(vh.ped_valid?`${vh.ped_min_ire.toFixed(2)} IRE`:'No dark ref')+` · ${vh.avi_label}`;
    const ireApp=vh.auto_ire0?vh.auto_ire0.applied_ire0:(lastDnr?lastDnr.ire0_applied:0);
    pSub.textContent=vh.ire0_auto?`Auto → ${ireApp?'0 IRE NTSC-J':'7.5 IRE US'}`:`Manual ${ireApp?'0 IRE NTSC-J':'7.5 IRE US'}`;
    pSub.className='health-sub'+(vh.ped_valid?'':' muted');
    updateIre0Status();
  }else{pedCard.hidden=true;}
  if(dh){
    repBar.hidden=false;
    el('reset-health').disabled=!token;
    el('health-log-meta').textContent=dh.samples?`${Math.round(dh.duration_s)}s · ${dh.chapters_logged} ch · ${dh.grade}`:'Collecting…';
  }else{repBar.hidden=true;}
}
el('reset-health').addEventListener('click',async()=>{
  const btn=el('reset-health');btn.disabled=true;
  try{
    const r=await fetch('/api/disc-health/reset',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},body:'{}'});
    if(r.ok)await refresh();
  }catch(e){}
  finally{btn.disabled=!token;}
});
let changingRate=false;
function showVideo(rate){el('video-section').hidden=!rate;if(!rate)return;el('video-rate').disabled=changingRate||!token;
el('video-rate').value=String(rate.requested);
el('video-status').textContent=rate.requested===rate.applied?'Active':'Waiting for the RF source to stop.';}
el('video-rate').addEventListener('change',async()=>{
changingRate=true;el('video-rate').disabled=true;
try{const r=await fetch('/api/video-rate',{method:'POST',headers:{'Content-Type':'application/json','X-Endgame-Token':token},
body:JSON.stringify({field_rate:Number(el('video-rate').value)})});if(!r.ok)throw Error();showVideo(await r.json());}
catch(e){el('video-status').textContent='Could not set the HDMI frame rate.';}
finally{changingRate=false;el('video-rate').disabled=!token;}});
function showCpu(values){
  const grid=el('cpu-grid');
  const rows=Object.entries(values||{}).map(([core,percent])=>{
    const row=document.createElement('div');row.className='cpu-row';
    const label=document.createElement('span');label.textContent='CPU '+core;
    const bar=document.createElement('meter');bar.max=100;bar.value=percent??0;
    bar.setAttribute('aria-label',label.textContent);bar.style.visibility=percent===null?'hidden':'visible';
    const value=document.createElement('output');value.textContent=percent===null?'—':percent+'%';
    row.append(label,bar,value);return row;
  });
  grid.replaceChildren(...(rows.length?rows:['CPU readings unavailable']));
}
const resamplerNames={best:'Best sinc',medium:'Medium sinc',cubic:'Cubic'};
function resamplerControl(id,setting,activeSetting,source){
  const select=el(id),status=el(id+'-status');
  let revision=0,busy=false,error='';
  select.addEventListener('change',async()=>{
    ++revision;busy=true;error='';select.disabled=true;
    try{
      const r=await fetch('/api/resampler',{method:'POST',headers:{'Content-Type':'application/json','X-Endgame-Token':token},
        body:JSON.stringify({[setting]:select.value})});
      if(!r.ok)throw Error();
    }catch(e){error='Could not save the '+source+' resampler.';}
    finally{busy=false;select.disabled=false;}
    await refresh();
  });
  return {revision:()=>revision,show(s,version){
    if(busy || revision!==version)return;
    select.disabled=Boolean(s.ethadc_cubic);select.value=s.ethadc_cubic?'cubic':s[setting];
    const active=s[activeSetting];
    const saved=resamplerNames[s[setting]];
    if(s.ethadc_cubic){
      status.textContent=(active&&active!=='cubic'?resamplerNames[active]+' is still active. ':'')+
        'ETHADC selects Cubic. Your saved choice is '+saved+'.';
      return;
    }
    status.textContent=error || (active===s[setting]?saved+' is active.':
      (active?resamplerNames[active]+' is active. ':'')+saved+' saved for the next '+
      (source==='analog'?'live ADC analog':'digital')+' decoder start.');
  }};
}
const controls=[resamplerControl('resampler','resampler','active_resampler','digital'),
                resamplerControl('analog-resampler','analog_resampler','active_analog_resampler','analog')];
let ac3OutBusy=false, ac3OutRevision=0, ac3OutError='';
el('ac3-output').addEventListener('change',async()=>{
  const sel=el('ac3-output');
  ac3OutRevision++;ac3OutBusy=true;ac3OutError='';sel.disabled=true;
  try{
    const r=await fetch('/api/ac3-output',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({ac3_output:sel.value})});
    if(!r.ok)throw Error();
  }catch(e){ac3OutError='Could not save AC-3 output mode.';}
  finally{ac3OutBusy=false;sel.disabled=!token;}
  await refresh();
});
function showAc3Output(s,rev){
  if(ac3OutBusy||rev!==ac3OutRevision)return;
  const sel=el('ac3-output'), st=el('ac3-output-status');
  const hw=s.audio_mode;
  sel.disabled=!token;
  sel.options[1].disabled=!hw;
  sel.value=s.ac3_output||'stereo';
  if(ac3OutError){st.textContent=ac3OutError;return;}
  if(!hw){st.textContent='2.0 Stereo PCM (5.1 bitstream requires 48 kHz HDMI fabric).';return;}
  const modeStr=hw.applied===3?'48 kHz IEC 61937 AC-3 active':hw.applied===2?'44.1 kHz IEC 61937 DTS active':hw.busy?'Switching HDMI audio mode…':'44.1 kHz LPCM active';
  st.textContent=(s.ac3_output==='bitstream'?'5.1 Bitstream selected':'2.0 Stereo PCM selected')+' · '+modeStr+'.';
}
let dtsOutBusy=false, dtsOutRevision=0, dtsOutError='';
el('dts-output').addEventListener('change',async()=>{
  const sel=el('dts-output');
  dtsOutRevision++;dtsOutBusy=true;dtsOutError='';sel.disabled=true;
  try{
    const r=await fetch('/api/dts-output',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({dts_output:sel.value})});
    if(!r.ok)throw Error();
  }catch(e){dtsOutError='Could not save DTS output mode.';}
  finally{dtsOutBusy=false;sel.disabled=!token;}
  await refresh();
});
function showDtsOutput(s,rev){
  if(dtsOutBusy||rev!==dtsOutRevision)return;
  const sel=el('dts-output'), st=el('dts-output-status');
  const hw=s.audio_mode;
  sel.disabled=!token;
  sel.options[1].disabled=!hw;
  sel.value=s.dts_output||'stereo';
  if(dtsOutError){st.textContent=dtsOutError;return;}
  if(!hw){st.textContent='2.0 Stereo PCM (5.1 bitstream requires IEC 61937 HDMI fabric).';return;}
  const modeStr=hw.applied===2?'44.1 kHz IEC 61937 DTS active':hw.applied===3?'48 kHz IEC 61937 AC-3 active':hw.busy?'Switching HDMI audio mode…':'44.1 kHz LPCM active';
  st.textContent=(s.dts_output==='bitstream'?'5.1 Bitstream selected':'2.0 Stereo PCM selected')+' · '+modeStr+'.';
}
let cxBusy=false, cxRevision=0, cxError='';
el('analog-cx').addEventListener('change',async()=>{
  const sel=el('analog-cx');
  cxRevision++;cxBusy=true;cxError='';sel.disabled=true;
  try{
    const r=await fetch('/api/analog-cx',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({analog_cx:sel.value})});
    if(!r.ok)throw Error();
  }catch(e){cxError='Could not save Analog CX setting.';}
  finally{cxBusy=false;sel.disabled=!token;}
  await refresh();
});
function showAnalogCx(s,rev){
  if(cxBusy||rev!==cxRevision)return;
  const sel=el('analog-cx'), st=el('analog-cx-status');
  sel.disabled=!token;
  sel.value=s.analog_cx||'auto';
  if(cxError){st.textContent=cxError;return;}
  const vbiCx=s.vbi&&s.vbi.cx!==null?(s.vbi.cx?'VBI CX On':'VBI CX Off'):'No VBI CX flag';
  st.textContent=sel.value==='auto'?'Auto · '+vbiCx+'.':sel.value==='on'?'Forced On (14 dB CX expander).':'Off.';
}
let chBusy=false, chRevision=0, chError='';
el('analog-channel').addEventListener('change',async()=>{
  const sel=el('analog-channel');
  chRevision++;chBusy=true;chError='';sel.disabled=true;
  try{
    const r=await fetch('/api/analog-channel',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({analog_channel:sel.value})});
    if(!r.ok)throw Error();
  }catch(e){chError='Could not save analog channel routing.';}
  finally{chBusy=false;sel.disabled=!token;}
  await refresh();
});
function showAnalogChannel(s,rev){
  if(chBusy||rev!==chRevision)return;
  const sel=el('analog-channel'), st=el('analog-channel-status');
  sel.disabled=!token;
  sel.value=s.analog_channel||'stereo';
  if(chError){st.textContent=chError;return;}
  st.textContent=sel.value==='left'?'Left channel (Ch 1) mirrored to both speakers (live).':sel.value==='right'?'Right channel (Ch 2) mirrored to both speakers (live).':'Stereo (Ch 1 + Ch 2).';
}
let lsBusy=false, lsRevision=0, lsError='', lsDragging=false;
async function applyLipSync(ms){
  lsRevision++;lsBusy=true;lsError='';
  el('lip-sync-status').textContent='Applying '+(ms>=0?'+':'')+ms+' ms…';
  try{
    const r=await fetch('/api/lip-sync',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({lip_sync_ms:ms})});
    if(!r.ok)throw Error();
  }catch(e){lsError='Could not save lip-sync delay.';}
  finally{lsBusy=false;}
  await refresh();
}
el('lip-sync').addEventListener('input',()=>{
  lsDragging=true;
  const v=Number(el('lip-sync').value);
  el('lip-sync-val').textContent=(v>0?'+':'')+v+' ms';
});
el('lip-sync').addEventListener('change',()=>{lsDragging=false;applyLipSync(Number(el('lip-sync').value));});
el('lip-sync-reset').addEventListener('click',()=>{el('lip-sync').value='0';el('lip-sync-val').textContent='0 ms';applyLipSync(0);});
function showLipSync(s,rev){
  if(lsBusy||lsDragging||rev!==lsRevision)return;
  const rng=el('lip-sync'), rst=el('lip-sync-reset'), st=el('lip-sync-status');
  const ms=Number(s.lip_sync_ms||0);
  rng.disabled=!token;rst.disabled=!token||ms===0;
  rng.value=String(ms);el('lip-sync-val').textContent=(ms>0?'+':'')+ms+' ms';
  if(lsError){st.textContent=lsError;return;}
  st.textContent=ms===0?'Default A/V sync (0 ms).':'Audio shifted '+(ms>0?'+'+ms+' ms later':ms+' ms earlier')+' (live).';
}
let zoomBusy=false, zoomRevision=0, zoomError='', zoomDragging=false;
async function applyZoom(mode,vshift){
  zoomRevision++;zoomBusy=true;zoomError='';
  const vstart=Math.max(0,Math.min(120,60+vshift));
  el('zoom-status').textContent='Applying at next frame…';
  try{
    const r=await fetch('/api/video-zoom',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({mode,vstart})});
    if(!r.ok)throw Error();
    showZoom(await r.json());
  }catch(e){zoomError='Could not apply display zoom.';el('zoom-status').textContent=zoomError;}
  finally{zoomRevision++;zoomBusy=false;el('video-zoom').disabled=!token;el('zoom-vshift').disabled=!token;el('zoom-vshift-reset').disabled=!token;}
}
el('video-zoom').addEventListener('change',()=>{
  const mode=Number(el('video-zoom').value);
  el('zoom-pan-wrap').hidden=(mode!==1);
  applyZoom(mode,Number(el('zoom-vshift').value));
});
el('zoom-vshift').addEventListener('input',()=>{
  zoomDragging=true;
  const sh=Number(el('zoom-vshift').value);
  el('zoom-vshift-val').textContent=(sh>0?'+':'')+sh+' ln';
});
el('zoom-vshift').addEventListener('change',()=>{zoomDragging=false;applyZoom(Number(el('video-zoom').value),Number(el('zoom-vshift').value));});
el('zoom-vshift-reset').addEventListener('click',()=>{el('zoom-vshift').value='0';el('zoom-vshift-val').textContent='0 ln';applyZoom(Number(el('video-zoom').value),0);});
function showZoom(z){
  const wrap=el('zoom-setting'), sec=el('video-section');
  if(!z){wrap.hidden=true;return;}
  sec.hidden=false;wrap.hidden=false;
  const sel=el('video-zoom'), rng=el('zoom-vshift'), rst=el('zoom-vshift-reset'), st=el('zoom-status');
  sel.disabled=!token||zoomBusy;rng.disabled=!token||zoomBusy;
  sel.value=String(z.mode_requested);
  const sh=(z.vstart_requested-60);
  if(!zoomDragging){rng.value=String(sh);el('zoom-vshift-val').textContent=(sh>0?'+':'')+sh+' ln';}
  el('zoom-pan-wrap').hidden=(z.mode_requested!==1);
  rst.disabled=!token||zoomBusy||sh===0;
  if(zoomError){st.textContent=zoomError;return;}
  const names=['4:3 Normal (960×720)','16:9 Letterbox Zoom (1280×720)','16:9 Squeeze LD (1280×720)'];
  const pend=z.mode_requested!==z.mode_applied||z.vstart_requested!==z.vstart_applied;
  st.textContent=pend?'Switching at next frame…':(names[z.mode_applied]||'4:3')+(z.mode_applied===1&&sh!==0?' · pan '+(sh>0?'+':'')+sh+' ln':'');
}
function dbToPct(db){return Math.max(0,Math.min(100,((db+60)/60)*100));}
function showAudioTelemetry(t){
  const sec=el('audio-health-section');
  if(!t){sec.hidden=true;return;}
  sec.hidden=false;
  const hasM=Boolean(t.has_meters);
  el('vu-meters').style.opacity=hasM?'1':'0.45';
  const lRms=hasM?dbToPct(t.rms_l_dbfs):0, rRms=hasM?dbToPct(t.rms_r_dbfs):0;
  const lPk=hasM?dbToPct(t.peak_l_dbfs):0, rPk=hasM?dbToPct(t.peak_r_dbfs):0;
  el('vu-l-bar').style.width=lRms.toFixed(1)+'%';el('vu-l-pk').style.left=lPk.toFixed(1)+'%';
  el('vu-r-bar').style.width=rRms.toFixed(1)+'%';el('vu-r-pk').style.left=rPk.toFixed(1)+'%';
  el('vu-l-val').textContent=hasM?(t.peak_l_dbfs<=-90?'−∞':t.peak_l_dbfs.toFixed(0)+' dB'):'Bitstream';
  el('vu-r-val').textContent=hasM?(t.peak_r_dbfs<=-90?'−∞':t.peak_r_dbfs.toFixed(0)+' dB'):'Bitstream';
  const cxRow=el('vu-cx-row');
  if(t.source==='analog'&&t.cx_enabled){
    cxRow.hidden=false;
    const gr=Math.max(0,Math.min(14,-Number(t.cx_gain_db||0)));
    el('vu-cx-bar').style.width=((gr/14)*100).toFixed(1)+'%';
    el('vu-cx-val').textContent=Number(t.cx_gain_db||0).toFixed(1)+' dB';
  }else{cxRow.hidden=true;}
  el('ah-codec').textContent=(t.codec||t.source)+' · '+(t.rate===48000?'48k':'44.1k');
  const lk=el('ah-lock');lk.textContent=t.locked?'Locked':'Acquiring';lk.className='audio-pill '+(t.locked?'ok':'warn');
  const errEl=el('ah-err');
  const extra=t.extra_label?(' · '+t.extra_errors+' '+t.extra_label):'';
  errEl.textContent=t.errors+' err'+extra;
  errEl.className='audio-pill '+(t.errors>0?'warn':'');
}
async function pollAudioMeters(){
  try{const r=await fetch('/api/audio-telemetry',{cache:'no-store'});if(r.ok){showAudioTelemetry(await r.json());}}catch(e){}
  setTimeout(pollAudioMeters,250);
}
let deintBusy=false, deintRevision=0;
let osdBusy=false, osdRevision=0, osdError='';
let ccBusy=false, ccRevision=0, ccError='';
let edgeMaskBusy=false, edgeMaskRevision=0, edgeMaskError='';
let wssBusy=false, wssRevision=0, wssError='';
function showOsd(state){
  const sec=el('osd-section'), box=el('video-osd'), st=el('osd-status');
  if(!state){sec.hidden=true;return;}
  sec.hidden=false;box.disabled=!token||osdBusy;box.checked=Boolean(state.requested);
  if(osdError){st.textContent=osdError;return;}
  st.textContent=state.requested===state.applied?(state.applied?'On (CLV/CAV, IVTC/BWDIF, audio & DNR on HDMI).':'Off.'):'Applying at next frame…';
}
el('video-osd').addEventListener('change',async()=>{
  const box=el('video-osd'), want=box.checked;
  osdRevision++;osdBusy=true;osdError='';box.disabled=true;
  el('osd-status').textContent=want?'Enabling OSD…':'Disabling OSD…';
  try{
    const r=await fetch('/api/video-osd',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({enabled:want})});
    if(!r.ok)throw Error();
    showOsd(await r.json());
  }catch(e){osdError='Could not change on-screen display.';}
  finally{osdRevision++;osdBusy=false;box.disabled=!token;}
  await refresh();
});
function showCc(state){
  const wrap=el('cc-setting'), sel=el('video-cc'), st=el('cc-status');
  if(!state){wrap.hidden=true;return;}
  el('osd-section').hidden=false;wrap.hidden=false;
  sel.disabled=!token||ccBusy;sel.value=state.mode||'off';
  if(ccError){st.textContent=ccError;return;}
  if(state.mode==='off'){
    st.textContent=state.present?'Line 21 CC signal detected (currently off).':'Off.';
  }else if(state.enabled_requested!==state.enabled_applied){
    st.textContent='Enabling '+state.mode.toUpperCase()+' at next frame…';
  }else{
    const prev=(state.lines&&state.lines.length)?(' · '+state.lines[state.lines.length-1]):'';
    st.textContent=state.present?(state.mode.toUpperCase()+' active'+prev):(state.mode.toUpperCase()+' enabled · waiting for Line 21 CC');
  }
}
el('video-cc').addEventListener('change',async()=>{
  const sel=el('video-cc'), mode=sel.value;
  ccRevision++;ccBusy=true;ccError='';sel.disabled=true;
  el('cc-status').textContent=mode==='off'?'Disabling captions…':'Enabling '+mode.toUpperCase()+'…';
  try{
    const r=await fetch('/api/video-cc',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({mode})});
    if(!r.ok)throw Error();
    showCc(await r.json());
  }catch(e){ccError='Could not change closed captions.';}
  finally{ccRevision++;ccBusy=false;sel.disabled=!token;}
  await refresh();
});
function showEdgeMask(state){
  const wrap=el('edge-mask-setting'), sel=el('video-edge-mask'), st=el('edge-mask-status');
  if(!state){wrap.hidden=true;return;}
  el('video-section').hidden=false;wrap.hidden=false;
  sel.disabled=!token||edgeMaskBusy;sel.value=String(state.requested);
  if(edgeMaskError){st.textContent=edgeMaskError;return;}
  const names=['Off (full raster)','Subtle (6V / 8H px)','Standard (12V / 16H px)','Wide (18V / 24H px)'];
  st.textContent=state.requested===state.applied?(names[state.applied]||'Off'):'Applying at next frame…';
}
el('video-edge-mask').addEventListener('change',async()=>{
  const sel=el('video-edge-mask'), mode=Number(sel.value);
  edgeMaskRevision++;edgeMaskBusy=true;edgeMaskError='';sel.disabled=true;
  el('edge-mask-status').textContent='Applying at next frame…';
  try{
    const r=await fetch('/api/video-edge-mask',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({mode})});
    if(!r.ok)throw Error();
    showEdgeMask(await r.json());
  }catch(e){edgeMaskError='Could not change overscan edge mask.';}
  finally{edgeMaskRevision++;edgeMaskBusy=false;sel.disabled=!token;}
  await refresh();
});
function showWss(state){
  const wrap=el('wss-wrap'), box=el('video-auto-squeeze'), st=el('wss-status');
  if(!state){wrap.hidden=true;return;}
  wrap.hidden=false;box.disabled=!token||wssBusy;box.checked=Boolean(state.auto_squeeze);
  if(wssError){st.textContent=wssError;return;}
  if(state.valid){
    st.textContent='Line 20 WSS: '+state.summary+(state.auto_engaged?' (auto-engaged)':'');
  }else{
    st.textContent=state.auto_squeeze?'Monitoring Line 20 WSS for 16:9 Squeeze LD.':'Auto-detect off.';
  }
}
el('video-auto-squeeze').addEventListener('change',async()=>{
  const box=el('video-auto-squeeze'), want=box.checked;
  wssRevision++;wssBusy=true;wssError='';box.disabled=true;
  try{
    const r=await fetch('/api/video-auto-squeeze',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({enabled:want})});
    if(!r.ok)throw Error();
    showWss(await r.json());
  }catch(e){wssError='Could not change Auto-Squeeze setting.';}
  finally{wssRevision++;wssBusy=false;box.disabled=!token;}
  await refresh();
});
function showDeint(state){
  const modeEl=el('deint'), cntEl=el('bwdif-fallbacks'), btn=el('reset-bwdif');
  btn.disabled=!state||!token||deintBusy;
  if(!state){modeEl.textContent='Unavailable';cntEl.textContent='—';return;}
  if(!state.active){modeEl.textContent='Idle';}
  else if(state.mode==='ivtc'){modeEl.textContent='IVTC (2:3 film)';}
  else{modeEl.textContent=state.cadence_locked?'BWDIF (combing guard)':'BWDIF';}
  cntEl.textContent=String(state.bwdif_fallbacks)+(state.bwdif_fallbacks>=65535?' (max)':'');
}
el('reset-bwdif').addEventListener('click',async()=>{
  const btn=el('reset-bwdif');
  deintRevision++;deintBusy=true;btn.disabled=true;
  try{
    const r=await fetch('/api/video-deint/reset',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:'{}'});
    if(!r.ok)throw Error();
    showDeint(await r.json());
  }catch(e){el('notice').textContent='Could not reset BWDIF fallback counter.';}
  finally{deintRevision++;deintBusy=false;btn.disabled=!token;}
});
async function refresh(){const request=++refreshVersion,versions=controls.map(c=>c.revision()),revision=correctionRevision,dnrRev=dnrRevision,ctiRev=ctiRevision,rfEqRev=rfEqRevision,fmWbRev=fmWbRevision,p2Rev=p2Revision,ac3Rev=ac3OutRevision,dtsRev=dtsOutRevision,cxRev=cxRevision,chRev=chRevision,lsRev=lsRevision,zRev=zoomRevision,deintRev=deintRevision,osdRev=osdRevision,ccRev=ccRevision,emRev=edgeMaskRevision,wssRev=wssRevision;try{const r=await fetch('/api/status',{cache:'no-store'});if(!r.ok)throw Error();
const s=await r.json();if(request!==refreshVersion)return;token=s.token;showCpu(s.cpu_percent);
controls.forEach((c,i)=>c.show(s,versions[i]));
showAc3Output(s,ac3Rev);
showDtsOutput(s,dtsRev);
showAnalogCx(s,cxRev);
showAnalogChannel(s,chRev);
showLipSync(s,lsRev);
if(!changingRate)showVideo(s.video_rate);
if(!zoomBusy&&!zoomDragging&&zRev===zoomRevision)showZoom(s.video_zoom);
if(!wssBusy&&wssRev===wssRevision)showWss(s.video_wss);
if(!edgeMaskBusy&&emRev===edgeMaskRevision)showEdgeMask(s.video_edge_mask);
showAudioTelemetry(s.audio_telemetry);
if(!correctionBusy&&revision===correctionRevision)showCorrection(s.rf_correction);
if(!presetBusy&&!dnrBusy&&dnrRev===dnrRevision)showDnr(s.video_dnr,s.ire0_auto);
if(!presetBusy&&!ctiBusy&&ctiRev===ctiRevision)showCti(s.video_cti);
if(!presetBusy&&!rfEqBusy&&rfEqRev===rfEqRevision)showRfEq(s.video_rf_eq);
if(!presetBusy&&!fmWbBusy&&fmWbRev===fmWbRevision)showFmWb(s.video_fm_wb);
if(!presetBusy&&!p2Busy&&p2Rev===p2Revision)showPhase2(s.video_phase2);
showSignalHealth(s);
if(!deintBusy&&deintRev===deintRevision)showDeint(s.video_deint);
if(!osdBusy&&osdRev===osdRevision)showOsd(s.video_osd);
if(!ccBusy&&ccRev===ccRevision)showCc(s.video_cc);
if(!sourceDirty)el('preference').value=s.preference;
el('preference').disabled=savingSource;el('save').disabled=savingSource||!sourceDirty;
el('rf-source').textContent=s.rf_source==='adc'?'Live ADC':s.selected?'PC replay':'Unknown';
el('selected').textContent=s.selected?(s.selected==='digital'?'Digital':s.selected==='ac3'?'AC-3':s.selected==='dts'?'DTS':'Analog')+(s.fallback?' (auto)':''):(s.state==='Idle'?'None':'Unknown');
el('vbi').textContent=s.vbi?s.vbi.summary:'Unavailable';
el('state').textContent=s.state;for(const k of ['analog','digital','ac3','dts'])el(k).textContent=(s.sources[k]&&s.sources[k].reason)||'Unknown';
el('notice').textContent=s.switching_available?s.message:'Playback status is unavailable. Audio preferences can still be saved.';}catch(e){if(request!==refreshVersion)return;token=null;showCpu({});
for(const id of ['preference','save','ac3-output','dts-output','analog-cx','analog-channel','lip-sync','lip-sync-reset','resampler','analog-resampler','ethadc-save','video-rate','video-zoom','zoom-vshift','zoom-vshift-reset','video-auto-squeeze','video-edge-mask','rf-correction','preset-default','preset-noisy_clv','preset-animation','preset-raw','dnr-y','dnr-c','dnr-cti','dnr-dehalo','dnr-rf-mtf','dnr-rf-eq','dnr-fm-wb','p2-rfsic','p2-yc-align','p2-asym-iq','p2-cfl','p2-b5-wiener','dnr-ire0','reset-bwdif','reset-health','video-osd','video-cc'])el(id).disabled=true;
for(const id of ['ac3-output-status','dts-output-status','analog-cx-status','analog-channel-status','lip-sync-status','resampler-status','analog-resampler-status','video-status','zoom-status','wss-status','edge-mask-status','ethadc-status','correction-status','preset-status','dnr-status','cti-status','rf-eq-status','fm-wb-status','phase2-status','osd-status','cc-status'])el(id).textContent='Status unavailable.';
el('state').textContent='Disconnected';el('rf-source').textContent='Unknown';el('selected').textContent='Unknown';el('vbi').textContent='Unknown';el('deint').textContent='Unknown';el('bwdif-fallbacks').textContent='—';for(const k of ['analog','digital','ac3','dts'])el(k).textContent='Unknown';
el('notice').textContent='Cannot reach the device. Status is unavailable.';}}
el('preference').addEventListener('change',()=>{sourceDirty=true;el('save').disabled=!token;el('source-feedback').textContent='Unsaved change.';});
el('form').addEventListener('submit',async e=>{e.preventDefault();savingSource=true;el('save').disabled=true;el('preference').disabled=true;
try{const r=await fetch('/api/preference',{method:'POST',headers:{'Content-Type':'application/json','X-Endgame-Token':token},
body:JSON.stringify({preference:el('preference').value})});if(!r.ok)throw Error();sourceDirty=false;
el('source-feedback').textContent='Audio source preference saved.';}
catch(e){el('source-feedback').textContent='Could not save the audio source. Try again.';}
finally{savingSource=false;await refresh();}});
refresh();pollStream();pollAudioMeters();setInterval(refresh,2000);"""

class CpuMeters:
    def __init__(self, path=Path("/proc/stat"), clock=time.monotonic):
        self.path, self.clock = path, clock
        self.lock = threading.Lock()
        self.previous = {}
        self.updated = float("-inf")
        self.values = {}
        self.sample()

    def sample(self):
        with self.lock:
            now = self.clock()
            if now - self.updated < 1:
                return self.values
            current = {}
            try:
                for line in self.path.read_text().splitlines():
                    fields = line.split()
                    if not fields or not fields[0].startswith("cpu") or not fields[0][3:].isdigit():
                        continue
                    # guest and guest_nice already count toward user and nice.
                    ticks = [int(n) for n in fields[1:9]]
                    idle = sum(ticks[3:5])
                    current[fields[0][3:]] = (sum(ticks), idle)
            except (OSError, ValueError):
                current.clear()
            values = {}
            for core, (total, idle) in current.items():
                last_total, last_idle = self.previous.get(core, (total, idle))
                elapsed = total - last_total
                values[core] = (round(100 * (1 - (idle-last_idle)/elapsed))
                                if elapsed > 0 and 0 <= idle-last_idle <= elapsed else None)
            self.previous, self.updated, self.values = current, now, values
            return values

def detect_local_ipv4():
    """Return the primary non-loopback IPv4 address of this host, or None if unavailable."""
    if os.name == "posix":
        try:
            proc = subprocess.run(
                ["ip", "-4", "-o", "addr", "show", "scope", "global", "up"],
                capture_output=True, text=True, timeout=1.0, check=False,
            )
            if proc.returncode == 0:
                fallback = None
                for line in proc.stdout.splitlines():
                    parts = line.split()
                    if len(parts) >= 4 and parts[2] == "inet":
                        iface = parts[1]
                        ip = parts[3].split("/", 1)[0]
                        if ip.startswith("127.") or ip == "0.0.0.0":
                            continue
                        if iface == "eth0":
                            return ip
                        if fallback is None:
                            fallback = ip
                if fallback is not None:
                    return fallback
        except OSError:
            pass
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("192.0.2.1", 80))
            ip = s.getsockname()[0]
            if ip and not ip.startswith("127.") and ip != "0.0.0.0":
                return ip
    except OSError:
        pass
    return None


def format_web_address(ip, port):
    if not ip:
        return None
    if port and port != 80:
        return f"{ip}:{port}"
    return ip


class Server(ThreadingHTTPServer):
    daemon_threads = True
    tls_context = None
    tls_names = ()
    def __init__(self, address, settings, capture=None,
                 video_rate_path=Path('/sys/class/misc/endgame-audio-return/device/video_rate'),
                 rf_correction_path=Path('/sys/class/misc/endgame-audio-return/device/rf_correction'),
                 video_dnr_path=Path('/sys/class/misc/endgame-audio-return/device/video_dnr'),
                 video_cti_path=Path('/sys/class/misc/endgame-audio-return/device/video_cti'),
                 video_rf_eq_path=Path('/sys/class/misc/endgame-audio-return/device/video_rf_eq'),
                 video_fm_wb_path=Path('/sys/class/misc/endgame-audio-return/device/video_fm_wb'),
                 video_phase2_path=Path('/sys/class/misc/endgame-audio-return/device/video_phase2'),
                 audio_mode_path=Path('/sys/class/misc/endgame-audio-return/device/audio_mode'),
                 vbi_path=Path('/sys/class/misc/endgame-audio-return/device/vbi'),
                 video_deint_path=Path('/sys/class/misc/endgame-audio-return/device/video_deint'),
                 video_osd_path=Path('/sys/class/misc/endgame-audio-return/device/video_osd'),
                 video_osd_cells_path=Path('/sys/class/misc/endgame-audio-return/device/video_osd_cells'),
                 video_cc_en_path=Path('/sys/class/misc/endgame-audio-return/device/video_cc_en'),
                 video_cc_cells_path=Path('/sys/class/misc/endgame-audio-return/device/video_cc_cells'),
                 video_edge_mask_path=Path('/sys/class/misc/endgame-audio-return/device/video_edge_mask'),
                 video_cc_path=Path('/sys/class/misc/endgame-audio-return/device/video_cc'),
                 video_wss_path=Path('/sys/class/misc/endgame-audio-return/device/video_wss'),
                 video_health_path=Path('/sys/class/misc/endgame-audio-return/device/video_health'),
                 video_zoom_path=Path('/sys/class/misc/endgame-audio-return/device/video_zoom'),
                 audio_ctrl_path=Path('/run/endgame-efm/audio.ctrl'),
                 audio_telemetry_path=Path('/run/endgame-efm/audio.telemetry'),
                 web_address_fn=None):
        self.cpu_meters = CpuMeters()
        self.settings = settings
        self.ethadc = None
        self.capture = capture
        self.video_rate_path = video_rate_path
        self.video_rate_lock = threading.Lock()
        self.rf_correction_path = rf_correction_path
        self.rf_correction_lock = threading.Lock()
        self.video_dnr_path = video_dnr_path
        self.video_dnr_lock = threading.Lock()
        self.video_cti_path = video_cti_path
        self.video_cti_lock = threading.Lock()
        self.video_rf_eq_path = video_rf_eq_path
        self.video_rf_eq_lock = threading.Lock()
        self.rf_eq_ctrl = RfEqAutoController()
        self._rf_eq_stop = threading.Event()
        self._rf_eq_thread = None
        self.video_fm_wb_path = video_fm_wb_path
        self.video_fm_wb_lock = threading.Lock()
        self.video_phase2_path = video_phase2_path
        self.video_phase2_lock = threading.Lock()
        self._p2_last_slope = 4
        self.audio_mode_path = audio_mode_path
        self.vbi_path = vbi_path
        self.video_deint_path = video_deint_path
        self.video_deint_lock = threading.Lock()
        self.video_osd_path = video_osd_path
        self.video_osd_cells_path = video_osd_cells_path
        self.video_cc_en_path = video_cc_en_path
        self.video_cc_cells_path = video_cc_cells_path
        self.video_edge_mask_path = video_edge_mask_path
        self.video_cc_path = video_cc_path
        self.video_wss_path = video_wss_path
        self.video_health_path = video_health_path
        self.video_osd_lock = threading.Lock()
        self.video_cc_lock = threading.Lock()
        self.video_health_lock = threading.Lock()
        self.auto_ire0_ctrl = AutoIre0Controller(confirm_polls=5, min_blocks_raw=4)
        self.disc_health = DiscHealthLogger(max_samples=7200)
        self._video_health_last = None
        self.video_zoom_path = video_zoom_path
        self.video_zoom_lock = threading.Lock()
        self.cc_decoder = Cea608Decoder(channel=self.settings.cc_mode)
        self._cc_last_payload = None
        self._wss_squeeze_hits = 0
        self._wss_clear_hits = 0
        self._wss_auto_engaged = False
        self._wss_manual_override = False
        self._wss_saved_zoom_mode = None
        self._wss_last = None
        self.audio_ctrl_path = audio_ctrl_path
        self.audio_ctrl_lock = threading.Lock()
        self.audio_telemetry_path = audio_telemetry_path
        self.web_address_fn = web_address_fn
        self._cached_web_addr = None
        self._cached_web_addr_ts = 0.0
        self._osd_last_web_addr = None
        self._osd_last_payload = None
        self._osd_stop = threading.Event()
        self._osd_thread = None
        self.token = secrets.token_urlsafe(32)
        super().__init__(address, Handler)
        self.restore_video_dnr()
        self.restore_video_cti()
        self.restore_video_fm_wb()
        self.restore_video_rf_eq()
        self.restore_video_phase2()
        self.restore_video_zoom()
        self.restore_video_osd()
        self.restore_video_cc()
        self.restore_video_edge_mask()
        self.restore_video_health()
        self.write_audio_ctrl()

    def current_web_address(self, force=False):
        if self.web_address_fn is not None:
            return self.web_address_fn()
        now = time.monotonic()
        if not force and self._cached_web_addr_ts > 0.0 and (now - self._cached_web_addr_ts) < 5.0:
            return self._cached_web_addr
        addr = format_web_address(detect_local_ipv4(), self.server_port)
        self._cached_web_addr = addr
        self._cached_web_addr_ts = now
        return addr

    def ensure_osd_thread(self):
        if self._osd_thread is None or not self._osd_thread.is_alive():
            self._osd_stop.clear()
            self._osd_thread = threading.Thread(target=self._osd_loop, name="osd-refresh", daemon=True)
            self._osd_thread.start()

    def server_close(self):
        self._osd_stop.set()
        self._rf_eq_stop.set()
        if self._osd_thread is not None and self._osd_thread.is_alive():
            self._osd_thread.join(timeout=1.0)
        if self._rf_eq_thread is not None and self._rf_eq_thread.is_alive():
            self._rf_eq_thread.join(timeout=1.0)
        super().server_close()

    def ensure_rf_eq_thread(self):
        if self._rf_eq_thread is None or not self._rf_eq_thread.is_alive():
            self._rf_eq_stop.clear()
            self._rf_eq_thread = threading.Thread(target=self._rf_eq_loop, name="rf-eq-auto", daemon=True)
            self._rf_eq_thread.start()

    def _rf_eq_step_locked(self):
        try:
            tel = parse_video_rf_eq_sysfs(self.video_rf_eq_path.read_text())
        except (OSError, ValueError):
            return None
        if self.settings.rf_eq == "auto":
            cmd = self.rf_eq_ctrl.step(tel)
            if cmd is not None:
                try:
                    self.video_rf_eq_path.write_text(f"{cmd}\n")
                    tel = parse_video_rf_eq_sysfs(self.video_rf_eq_path.read_text())
                except (OSError, ValueError):
                    pass
        return tel

    def _rf_eq_loop(self):
        while not self._rf_eq_stop.wait(0.5):
            want_eq = self.settings.rf_eq == "auto"
            want_b5 = self.settings.b5_wiener == 1
            if not want_eq and not want_b5:
                continue
            tel = None
            with self.video_rf_eq_lock:
                if self.settings.rf_eq == "auto":
                    tel = self._rf_eq_step_locked()
                elif want_b5:
                    try:
                        tel = parse_video_rf_eq_sysfs(self.video_rf_eq_path.read_text())
                    except (OSError, ValueError):
                        tel = None
            if want_b5 and tel is not None and tel.valid:
                want_slope = rho_db_to_b5_slope(tel.rho_db)
                with self.video_phase2_lock:
                    if self.settings.b5_wiener == 1 and want_slope != self._p2_last_slope:
                        if self.phase2_state(self.video_phase2_path) is not None:
                            try:
                                self.video_phase2_path.write_text(
                                    f"{self.settings.rfsic} {self.settings.yc_align} "
                                    f"{self.settings.asym_iq} {self.settings.cfl} "
                                    f"{self.settings.b5_wiener} {want_slope}\n"
                                )
                                self._p2_last_slope = want_slope
                            except OSError:
                                pass

    def restore_video_phase2(self):
        with self.video_phase2_lock:
            state = self.phase2_state(self.video_phase2_path)
            if state is None:
                return
            self._p2_last_slope = state["b5_slope"]
            if self.settings.b5_wiener == 1:
                self.ensure_rf_eq_thread()
            if (state["rfsic"] == self.settings.rfsic and
                    state["yc_align"] == self.settings.yc_align and
                    state["asym_iq"] == self.settings.asym_iq and
                    state["cfl"] == self.settings.cfl and
                    state["b5_wiener"] == self.settings.b5_wiener):
                return
            try:
                self.video_phase2_path.write_text(
                    f"{self.settings.rfsic} {self.settings.yc_align} "
                    f"{self.settings.asym_iq} {self.settings.cfl} "
                    f"{self.settings.b5_wiener} {self._p2_last_slope}\n"
                )
            except OSError:
                pass

    def restore_video_rf_eq(self):
        with self.video_rf_eq_lock:
            try:
                tel = parse_video_rf_eq_sysfs(self.video_rf_eq_path.read_text())
            except (OSError, ValueError):
                return
            self.rf_eq_ctrl.reset()
            if self.settings.rf_eq == "auto":
                self._rf_eq_step_locked()
                self.ensure_rf_eq_thread()
            elif tel.req != 0:
                try:
                    self.video_rf_eq_path.write_text("0\n")
                except OSError:
                    pass

    def restore_video_fm_wb(self):
        with self.video_fm_wb_lock:
            state = self.switch_state(self.video_fm_wb_path)
            if state is None or state["requested"] == self.settings.fm_wb:
                return
            try:
                self.video_fm_wb_path.write_text(f"{self.settings.fm_wb}\n")
            except OSError:
                pass

    def push_osd_cells(self, force=False, web_address=None, idle_only=False):
        if web_address is None:
            web_address = self.current_web_address(force=force)
        if idle_only and not force and web_address == self._osd_last_web_addr and self._osd_last_payload is not None:
            return
        if idle_only:
            payload = render_osd_payload(None, None, None, None, None, web_address=web_address)
        else:
            payload = render_osd_payload(
                self.vbi(), self.video_deint(), self.settings.status(),
                self.video_dnr(), self.video_cti(),
                web_address=web_address,
            )
        if not force and payload == self._osd_last_payload:
            self._osd_last_web_addr = web_address
            return
        try:
            self.video_osd_cells_path.write_text(payload)
            self._osd_last_payload = payload
            self._osd_last_web_addr = web_address
        except OSError:
            pass

    def restore_video_osd(self):
        with self.video_osd_lock:
            state = self.switch_state(self.video_osd_path)
            if state is None:
                return
            want = 1 if self.settings.osd else 0
            # Always populate char RAM (including Row 3 idle IP subtitle) so FPGA transitions
            # from "Booting..." to the live web-UI address even when status OSD is disabled.
            self.push_osd_cells(force=True)
            self.ensure_osd_thread()
            if state["requested"] == want:
                return
            try:
                self.video_osd_path.write_text(f"{want}\n")
            except OSError:
                pass

    def push_cc_cells(self, force=False):
        payload = self.cc_decoder.render_osd_payload()
        if not force and payload == self._cc_last_payload:
            return
        try:
            self.video_cc_cells_path.write_text(payload)
            self._cc_last_payload = payload
        except OSError:
            pass

    def restore_video_cc(self):
        with self.video_cc_lock:
            state = self.switch_state(self.video_cc_en_path)
            if state is None:
                return
            self.cc_decoder.set_channel(self.settings.cc_mode)
            want = 1 if self.settings.cc_mode != "off" else 0
            self.push_cc_cells(force=True)
            self.ensure_osd_thread()
            if state["requested"] == want:
                return
            try:
                self.video_cc_en_path.write_text(f"{want}\n")
            except OSError:
                pass

    def restore_video_edge_mask(self):
        with self.video_osd_lock:
            state = self.edge_mask_state(self.video_edge_mask_path)
            if state is None or state["requested"] == self.settings.edge_mask:
                return
            try:
                self.video_edge_mask_path.write_text(f"{self.settings.edge_mask}\n")
            except OSError:
                pass

    def _video_signal_active(self):
        deint = self.video_deint()
        if deint is None:
            return True
        return bool(deint.get("active", True))

    def poll_video_cc(self):
        video_active = self._video_signal_active()
        with self.video_cc_lock:
            try:
                raw = self.video_cc_path.read_text()
            except OSError:
                return
            parsed = parse_video_cc_sysfs(raw)
            if parsed is None:
                return
            present, pairs = parsed
            present = bool(present and video_active)
            changed = False
            now = time.monotonic()
            if self.settings.cc_mode != "off":
                for parity, b1, b2 in pairs:
                    if self.cc_decoder.feed_pair(parity, b1, b2, now=now):
                        changed = True
                if self.cc_decoder.tick(present, now=now):
                    changed = True
                if changed:
                    self.push_cc_cells(force=False)
            else:
                self.cc_decoder.present = present

    def poll_video_wss(self):
        try:
            wss = parse_wss_sysfs(self.video_wss_path.read_text())
        except OSError:
            return
        if wss is None:
            return
        if not self._video_signal_active():
            wss = dict(wss, valid=False, is_squeeze=False)
        self._wss_last = wss
        if not self.settings.auto_squeeze:
            self._wss_squeeze_hits = 0
            self._wss_clear_hits = 0
            return
        if wss["valid"] and wss["is_squeeze"]:
            self._wss_squeeze_hits += 1
            self._wss_clear_hits = 0
            if self._wss_squeeze_hits >= 3 and not self._wss_auto_engaged and not self._wss_manual_override:
                with self.video_zoom_lock:
                    if not self._wss_auto_engaged and not self._wss_manual_override:
                        cur = self.zoom_state(self.video_zoom_path)
                        if cur is not None and cur["mode_requested"] != 2:
                            self._wss_saved_zoom_mode = cur["mode_requested"]
                            try:
                                self.video_zoom_path.write_text(f"2 {cur['vstart_requested']}\n")
                                self._wss_auto_engaged = True
                            except OSError:
                                pass
        else:
            self._wss_clear_hits += 1
            self._wss_squeeze_hits = 0
            if self._wss_clear_hits >= 3:
                with self.video_zoom_lock:
                    self._wss_manual_override = False
                    if self._wss_auto_engaged:
                        restore_mode = self.settings.zoom_mode if self._wss_saved_zoom_mode is None else self._wss_saved_zoom_mode
                        cur = self.zoom_state(self.video_zoom_path)
                        if cur is not None:
                            try:
                                self.video_zoom_path.write_text(f"{restore_mode} {cur['vstart_requested']}\n")
                            except OSError:
                                pass
                        self._wss_auto_engaged = False
                        self._wss_saved_zoom_mode = None

    def restore_video_health(self):
        try:
            health = parse_video_health_sysfs(self.video_health_path.read_text())
        except OSError:
            return
        if health is not None:
            self._video_health_last = health
            self.ensure_osd_thread()

    def poll_video_health(self, log_sample=True):
        health = None
        try:
            health = parse_video_health_sysfs(self.video_health_path.read_text())
        except OSError:
            health = None
        deint = self.video_deint()
        video_active = (deint is None) or bool(deint.get("active", True))
        if health is not None:
            if not video_active:
                health = dict(health, ped_valid=False)
            self._video_health_last = health
            if video_active and self.settings.ire0_auto:
                with self.video_health_lock:
                    target = self.auto_ire0_ctrl.observe(health, self.settings.ire0)
                if target is not None:
                    with self.video_dnr_lock:
                        if self.settings.ire0_auto:
                            cur = self.dnr_state(self.video_dnr_path)
                            if cur is not None and cur["ire0_requested"] != target:
                                try:
                                    self.video_dnr_path.write_text(
                                        f"{cur['y_requested']} {cur['c_requested']} "
                                        f"{cur['dehalo_requested']} {cur['rf_mtf_requested']} {target}\n"
                                    )
                                    self.settings.save(ire0=target)
                                except OSError:
                                    pass
        if log_sample:
            if not video_active or (health is not None and not health["ped_valid"]):
                self.disc_health.pause_idle(health)
            else:
                phase2 = self.video_phase2()
                rf_eq = self.video_rf_eq()
                if health is not None or phase2 is not None or rf_eq is not None:
                    self.disc_health.observe(
                        health=health,
                        phase2=phase2,
                        rf_eq=rf_eq,
                        vbi=self.vbi(),
                        deint=deint,
                        audio=self.audio_telemetry(),
                    )

    def _osd_loop(self):
        tick = 0
        while not self._osd_stop.wait(0.10):
            tick += 1
            # Drain 16-entry Line 21 CC FIFO at 10 Hz when CC enabled (or probe presence at 2 Hz)
            if self.settings.cc_mode != "off" or (tick % 5 == 0):
                self.poll_video_cc()
            # Poll Line 20 WSS & Auto-Squeeze LD controller at ~3.3 Hz
            if tick % 3 == 0:
                self.poll_video_wss()
            # Poll video_health at 2 Hz for Auto-IRE0 and log Disc Health timeline at 1 Hz
            if tick % 5 == 0:
                self.poll_video_health(log_sample=(tick % 10 == 0))
            # Refresh top status OSD at ~3.3 Hz when enabled, or Row 3 idle IP every 2 s when off
            if self.settings.osd:
                if tick % 3 == 0:
                    web_addr = self.current_web_address()
                    with self.video_osd_lock:
                        state = self.switch_state(self.video_osd_path)
                        if state is not None and state["requested"]:
                            self.push_osd_cells(force=False, web_address=web_addr, idle_only=False)
            elif tick % 20 == 0:
                web_addr = self.current_web_address()
                with self.video_osd_lock:
                    if self.switch_state(self.video_osd_path) is not None:
                        self.push_osd_cells(force=False, web_address=web_addr, idle_only=True)

    def restore_video_cti(self):
        with self.video_cti_lock:
            state = self.cti_state(self.video_cti_path)
            if state is None or state["requested"] == self.settings.cti:
                return
            try:
                self.video_cti_path.write_text(f"{self.settings.cti}\n")
            except OSError:
                pass

    def restore_video_dnr(self):
        with self.video_dnr_lock:
            state = self.dnr_state(self.video_dnr_path)
            if state is None:
                return
            if (state["y_requested"] == self.settings.dnr_y and
                    state["c_requested"] == self.settings.dnr_c and
                    state["dehalo_requested"] == self.settings.dehalo and
                    state["rf_mtf_requested"] == self.settings.rf_mtf and
                    state["ire0_requested"] == self.settings.ire0):
                return
            try:
                self.video_dnr_path.write_text(
                    f"{self.settings.dnr_y} {self.settings.dnr_c} {self.settings.dehalo} {self.settings.rf_mtf} {self.settings.ire0}\n"
                )
            except OSError:
                pass

    def video_rate(self):
        return self.switch_state(self.video_rate_path)

    def video_dnr(self):
        return self.dnr_state(self.video_dnr_path)

    def video_cti(self):
        return self.cti_state(self.video_cti_path)

    def video_fm_wb(self):
        return self.switch_state(self.video_fm_wb_path)

    def restore_video_zoom(self):
        with self.video_zoom_lock:
            state = self.zoom_state(self.video_zoom_path)
            if state is None:
                return
            if (state["mode_requested"] == self.settings.zoom_mode and
                    state["vstart_requested"] == self.settings.zoom_vstart):
                return
            try:
                self.video_zoom_path.write_text(f"{self.settings.zoom_mode} {self.settings.zoom_vstart}\n")
            except OSError:
                pass

    def write_audio_ctrl(self):
        with self.audio_ctrl_lock:
            try:
                parent = self.audio_ctrl_path.parent
                if not parent.exists():
                    return
                tmp = self.audio_ctrl_path.with_name(f"{self.audio_ctrl_path.name}.{os.getpid()}.tmp")
                tmp.write_text(f"analog_channel={self.settings.analog_channel}\nlip_sync_ms={self.settings.lip_sync_ms}\n")
                os.replace(tmp, self.audio_ctrl_path)
            except OSError:
                pass

    def video_zoom(self):
        return self.zoom_state(self.video_zoom_path)

    def audio_telemetry(self):
        try:
            data = json.loads(self.audio_telemetry_path.read_text())
            if isinstance(data, dict) and "ts" in data and -3.0 <= (time.time() - float(data["ts"])) <= 3.0:
                return data
        except (OSError, ValueError, TypeError):
            pass
        return None

    def video_phase2(self):
        return self.phase2_state(self.video_phase2_path)

    def video_rf_eq(self):
        with self.video_rf_eq_lock:
            try:
                tel = parse_video_rf_eq_sysfs(self.video_rf_eq_path.read_text())
            except (OSError, ValueError):
                return None
            return dict(
                mode=self.settings.rf_eq,
                requested=tel.req,
                applied=tel.applied,
                locked=self.rf_eq_ctrl.locked,
                seq=tel.seq,
                valid=tel.valid,
                rho_db=round(tel.rho_db, 2),
                dphi_deg=round(tel.dphi_deg, 2),
                coherence=round(tel.coherence, 3),
            )

    def audio_mode(self):
        return self.audio_mode_state(self.audio_mode_path)

    def vbi(self):
        try:
            return parse_vbi_sysfs(self.vbi_path.read_text())
        except OSError:
            return None

    def video_deint(self):
        return self.deint_state(self.video_deint_path)

    def video_osd(self):
        return self.switch_state(self.video_osd_path)

    def video_cc(self):
        with self.video_cc_lock:
            en = self.switch_state(self.video_cc_en_path)
            if en is None:
                return None
            return dict(
                mode=self.settings.cc_mode,
                enabled_requested=bool(en["requested"]),
                enabled_applied=bool(en["applied"]),
                present=bool(self.cc_decoder.present),
                lines=self.cc_decoder.displayed_lines(),
            )

    def video_edge_mask(self):
        return self.edge_mask_state(self.video_edge_mask_path)

    def video_wss(self):
        try:
            wss = parse_wss_sysfs(self.video_wss_path.read_text())
        except OSError:
            return None
        if wss is None:
            return None
        wss["auto_squeeze"] = bool(self.settings.auto_squeeze)
        wss["auto_engaged"] = bool(self._wss_auto_engaged)
        return wss

    def video_health(self):
        try:
            health = parse_video_health_sysfs(self.video_health_path.read_text())
        except OSError:
            return None
        if health is None:
            return None
        self._video_health_last = health
        health["ire0_auto"] = bool(self.settings.ire0_auto)
        health["auto_ire0"] = self.auto_ire0_ctrl.status(self.settings.ire0, health)
        return health

    def disc_health_summary(self):
        s = self.disc_health.summary()
        if (s["samples"] > 0 or self._video_health_last is not None or
                self.video_health_path.exists() or self.video_phase2_path.exists() or
                self.video_rf_eq_path.exists()):
            return s
        return None

    @staticmethod
    def edge_mask_state(path):
        try:
            parts = list(map(int, path.read_text().split()))
            if len(parts) == 2 and all(v in EDGE_MASK_MODES for v in parts):
                return dict(requested=parts[0], applied=parts[1])
        except (OSError, ValueError):
            pass
        return None

    @staticmethod
    def deint_state(path):
        try:
            parts = list(map(int, path.read_text().split()))
            if (len(parts) == 5 and all(v in (0, 1) for v in parts[:4]) and
                    0 <= parts[4] <= 65535):
                active, mode_ivtc, locked, film_req, fallbacks = parts
                mode = ("ivtc" if mode_ivtc else "bwdif") if active else "idle"
                return dict(active=bool(active), mode=mode,
                            cadence_locked=bool(locked), film_request=bool(film_req),
                            bwdif_fallbacks=fallbacks)
        except (OSError, ValueError):
            pass
        return None

    @staticmethod
    def audio_mode_state(path):
        try:
            parts = list(map(int, path.read_text().split()))
            if len(parts) == 3 and parts[0] in (0, 1, 2, 3) and parts[1] in (0, 1, 2, 3) and parts[2] in (0, 1):
                return dict(requested=parts[0], applied=parts[1], busy=bool(parts[2]))
        except (OSError, ValueError):
            pass
        return None

    @staticmethod
    def dnr_state(path):
        try:
            parts = list(map(int, path.read_text().split()))
            if len(parts) == 4 and all(v in (0, 1, 2, 3) for v in parts):
                y_req, c_req, y_app, c_app = parts
                return dict(y_requested=y_req, c_requested=c_req, y_applied=y_app, c_applied=c_app,
                            dehalo_requested=0, dehalo_applied=0, rf_mtf_requested=0, rf_mtf_applied=0,
                            ire0_requested=0, ire0_applied=0)
            if len(parts) == 6 and all(v in (0, 1, 2, 3) for v in parts):
                y_req, c_req, y_app, c_app, dh_req, dh_app = parts
                return dict(y_requested=y_req, c_requested=c_req, y_applied=y_app, c_applied=c_app,
                            dehalo_requested=dh_req, dehalo_applied=dh_app, rf_mtf_requested=0, rf_mtf_applied=0,
                            ire0_requested=0, ire0_applied=0)
            if (len(parts) == 8 and all(v in (0, 1, 2, 3) for v in parts[:6]) and
                    all(v in (0, 1) for v in parts[6:])):
                y_req, c_req, y_app, c_app, dh_req, dh_app, mtf_req, mtf_app = parts
                return dict(y_requested=y_req, c_requested=c_req, y_applied=y_app, c_applied=c_app,
                            dehalo_requested=dh_req, dehalo_applied=dh_app,
                            rf_mtf_requested=mtf_req, rf_mtf_applied=mtf_app,
                            ire0_requested=0, ire0_applied=0)
            if (len(parts) == 10 and all(v in (0, 1, 2, 3) for v in parts[:6]) and
                    all(v in (0, 1) for v in parts[6:])):
                y_req, c_req, y_app, c_app, dh_req, dh_app, mtf_req, mtf_app, ire0_req, ire0_app = parts
                return dict(y_requested=y_req, c_requested=c_req, y_applied=y_app, c_applied=c_app,
                            dehalo_requested=dh_req, dehalo_applied=dh_app,
                            rf_mtf_requested=mtf_req, rf_mtf_applied=mtf_app,
                            ire0_requested=ire0_req, ire0_applied=ire0_app)
        except (OSError, ValueError):
            pass
        return None

    @staticmethod
    def phase2_state(path):
        try:
            parts = list(map(int, path.read_text().split()))
            if (len(parts) == 14 and all(v in (0, 1) for v in parts[:5]) and
                    0 <= parts[5] <= 15 and parts[6] in (0, 1) and
                    -32 <= parts[7] <= 31 and 0 <= parts[8] <= 255 and
                    parts[9] in (0, 1) and parts[10] in (0, 1) and
                    0 <= parts[11] <= 3 and 0 <= parts[12] <= 1023 and 0 <= parts[13] <= 1023):
                (rfsic, yc_align, asym_iq, cfl, b5_wiener, b5_slope, yc_locked,
                 yc_shift_q3, b5_sig_h0_q6, rfsic_active, lms_locked, carr_ok,
                 wl_mag10, wr_mag10) = parts
                return dict(
                    rfsic=rfsic, yc_align=yc_align, asym_iq=asym_iq, cfl=cfl,
                    b5_wiener=b5_wiener, b5_slope=b5_slope,
                    yc_locked=bool(yc_locked), yc_shift_px=round(yc_shift_q3 / 8.0, 3),
                    b5_noise_ire=round(b5_sig_h0_q6 / 64.0, 2),
                    rfsic_active=bool(rfsic_active), lms_locked=bool(lms_locked),
                    carr_l_ok=bool((carr_ok >> 1) & 1), carr_r_ok=bool(carr_ok & 1),
                    wl_mag_ire=round(wl_mag10 / 64.0, 2), wr_mag_ire=round(wr_mag10 / 64.0, 2),
                )
        except (OSError, ValueError):
            pass
        return None

    @staticmethod
    def zoom_state(path):
        try:
            parts = list(map(int, path.read_text().split()))
            if (len(parts) == 4 and parts[0] in ZOOM_MODES and parts[2] in ZOOM_MODES and
                    ZOOM_VSTART_MIN <= parts[1] <= ZOOM_VSTART_MAX and
                    ZOOM_VSTART_MIN <= parts[3] <= ZOOM_VSTART_MAX):
                return dict(mode_requested=parts[0], vstart_requested=parts[1],
                            mode_applied=parts[2], vstart_applied=parts[3])
        except (OSError, ValueError):
            pass
        return None

    @staticmethod
    def cti_state(path):
        try:
            parts = list(map(int, path.read_text().split()))
            if len(parts) == 2 and all(v in DNR_MODES for v in parts):
                return dict(requested=parts[0], applied=parts[1])
        except (OSError, ValueError):
            pass
        return None

    @staticmethod
    def switch_state(path):
        try:
            requested, applied = map(int, path.read_text().split())
            if requested in (0, 1) and applied in (0, 1):
                return dict(requested=requested, applied=applied)
        except (OSError, ValueError):
            pass
        return None

    def capture_status(self):
        if self.capture is None:
            return dict(phase='unavailable', can_capture=False, message='RF capture is not enabled on this dashboard.')
        state = self.capture.status()
        live = self.settings.status()
        adc = live.get('rf_source') == 'adc' and live.get('state') == 'Running'
        state['can_capture'] = state['supported'] and state['phase'] == 'idle' and adc
        if state['phase'] == 'idle':
            state['message'] = ('Ready. Press Capture RF when the scene appears.' if state['can_capture'] else
                                'Live ADC playback is required.' if state['supported'] else 'RF recorder is not available on this image.')
        return state

class Handler(BaseHTTPRequestHandler):
    def setup(self):
        self.request.settimeout(5)
        if self.server.tls_context and self.request.recv(1, socket.MSG_PEEK) == b"\x16":
            self.request = self.server.tls_context.wrap_socket(self.request, server_side=True)
        super().setup()

    def finish(self):
        try:
            super().finish()
        finally:
            if isinstance(self.connection, ssl.SSLSocket):
                self.connection.close()

    def reply(self, status, data, content_type="application/json"):
        body = json.dumps(data).encode() if content_type == "application/json" else data.encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type + "; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Content-Security-Policy", "default-src 'self'; style-src 'unsafe-inline'; frame-ancestors 'none'")
        self.end_headers()
        self.wfile.write(body)

    def valid_host(self):
        raw = self.headers.get("Host", "").strip()
        if not raw or any(c.isspace() for c in raw):
            return False
        try:
            parsed = urlsplit("http://" + raw)
            host = parsed.hostname
        except ValueError:
            return False
        if not host or parsed.path or parsed.query or parsed.fragment or parsed.username or parsed.password:
            return False
        bind = self.server.server_address[0]
        allowed = {bind}
        if bind in ("0.0.0.0", ""):
            try:
                allowed.add(self.connection.getsockname()[0])
            except OSError:
                pass
            allowed.add("127.0.0.1")
        if isinstance(self.connection, ssl.SSLSocket):
            allowed.update(self.server.tls_names)
        if "127.0.0.1" in allowed:
            allowed.add("localhost")
        return host in allowed

    def do_GET(self):
        if not self.valid_host():
            return self.reply(403, {"error": "Use the device address"})
        if self.path == "/":
            return self.reply(200, PAGE, "text/html")
        if self.path == "/app.js":
            return self.reply(200, JS, "text/javascript")
        if self.path == "/api/status":
            return self.reply(200, dict(self.server.settings.status(), token=self.server.token, cpu_percent=self.server.cpu_meters.sample(),
                                        ethadc_cubic=bool(self.server.ethadc and ethadc_enabled(self.server.ethadc.path)),
                                        video_rate=self.server.video_rate(),
                                        rf_correction=self.server.switch_state(self.server.rf_correction_path),
                                        video_dnr=self.server.video_dnr(),
                                        video_cti=self.server.video_cti(),
                                        video_rf_eq=self.server.video_rf_eq(),
                                        video_fm_wb=self.server.video_fm_wb(),
                                        video_phase2=self.server.video_phase2(),
                                        video_zoom=self.server.video_zoom(),
                                        audio_telemetry=self.server.audio_telemetry(),
                                        audio_mode=self.server.audio_mode(),
                                        vbi=self.server.vbi(),
                                        video_deint=self.server.video_deint(),
                                        video_osd=self.server.video_osd(),
                                        video_cc=self.server.video_cc(),
                                        video_edge_mask=self.server.video_edge_mask(),
                                        video_wss=self.server.video_wss(),
                                        video_health=self.server.video_health(),
                                        disc_health=self.server.disc_health_summary()))
        if self.path == '/api/disc-health/report.json':
            body = self.server.disc_health.to_json().encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Content-Disposition", 'attachment; filename="ld-endgame-disc-health.json"')
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path == '/api/disc-health/report.csv':
            body = self.server.disc_health.to_csv().encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "text/csv; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Content-Disposition", 'attachment; filename="ld-endgame-disc-health.csv"')
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path == '/api/audio-telemetry':
            return self.reply(200, self.server.audio_telemetry())
        if self.path == '/api/ethadc' and self.server.ethadc is not None:
            try:
                return self.reply(200, self.server.ethadc.status())
            except (OSError, subprocess.SubprocessError, ValueError, KeyError):
                return self.reply(503, {"error": "Could not read ETHADC status."})
        if self.path == '/api/rf/status':
            return self.reply(200, self.server.capture_status())
        if self.path.startswith('/api/rf/') and self.server.capture is not None:
            parts = self.path.split('/')
            if len(parts) != 5:
                return self.reply(404, {'error': 'Not found'})
            try:
                data, lock = self.server.capture.download(parts[3], parts[4])
            except (ValueError, OSError):
                return self.reply(409, {'error': 'Recording is not ready for download'})
            with data, lock:
                self.send_response(200)
                self.send_header('Content-Type', 'application/octet-stream')
                self.send_header('Content-Length', str(os.fstat(data.fileno()).st_size))
                suffix = '.lds' if parts[4] == 'capture.lds' else '.json'
                self.send_header('Content-Disposition', f'attachment; filename="ld-endgame-{parts[3]}{suffix}"')
                self.send_header('Cache-Control', 'no-store')
                self.send_header('X-Content-Type-Options', 'nosniff')
                self.end_headers()
                try:
                    shutil.copyfileobj(data, self.wfile, length=65536)
                except (OSError, TimeoutError):
                    pass  # Retain the recording for a download retry.
            return
        self.reply(404, {"error": "Not found"})

    def do_POST(self):
        if not self.valid_host():
            return self.reply(403, {"error": "Use the device address"})
        if self.path not in ("/api/preference", "/api/resampler", "/api/ac3-output", "/api/dts-output", "/api/analog-cx", "/api/analog-channel", "/api/lip-sync", '/api/rf/capture', '/api/rf/discard', '/api/video-rate', '/api/video-zoom', '/api/video-edge-mask', '/api/video-auto-squeeze', '/api/video-ire0-auto', '/api/disc-health/reset', '/api/rf-correction', '/api/video-dnr', '/api/video-cti', '/api/video-rf-eq', '/api/video-fm-wb', '/api/video-phase2', '/api/video-preset', '/api/video-deint/reset', '/api/video-osd', '/api/video-cc', '/api/ethadc'):
            return self.reply(404, {"error": "Not found"})
        if not secrets.compare_digest(self.headers.get("X-Endgame-Token", ""), self.server.token):
            return self.reply(403, {"error": "Reload this device page"})
        origin = self.headers.get("Origin")
        if origin and urlsplit(origin).netloc.lower() != self.headers.get("Host", "").strip().lower():
            return self.reply(403, {"error": "Wrong origin"})
        try:
            length = int(self.headers.get("Content-Length", "0"))
            content_type = self.headers.get("Content-Type", "").split(";", 1)[0].strip().lower()
            if not 0 < length <= 256 or content_type != "application/json":
                raise ValueError()
            data = json.loads(self.rfile.read(length))
            if self.path == '/api/video-osd':
                if not isinstance(data, dict) or set(data) != {'enabled'} or type(data['enabled']) is not bool:
                    return self.reply(400, {'error': 'Expected a boolean enabled value'})
                want = data['enabled']
                path = self.server.video_osd_path
                with self.server.video_osd_lock:
                    if self.server.switch_state(path) is None:
                        return self.reply(409, {'error': 'On-screen display is unavailable'})
                    if want:
                        self.server.push_osd_cells(force=True)
                        self.server.ensure_osd_thread()
                    try:
                        path.write_text('1\n' if want else '0\n')
                    except OSError:
                        return self.reply(503, {'error': 'On-screen display write failed'})
                    state = self.server.switch_state(path)
                    if state is None or state['requested'] != (1 if want else 0):
                        return self.reply(503, {'error': 'On-screen display readback failed'})
                    try:
                        self.server.settings.save(osd=want)
                    except OSError:
                        return self.reply(503, {'error': 'Could not persist on-screen display setting'})
                return self.reply(200, state)
            if self.path == '/api/video-cc':
                if not isinstance(data, dict) or set(data) != {'mode'} or data['mode'] not in CC_MODES:
                    return self.reply(400, {'error': 'Expected mode off, cc1, cc2, cc3, or cc4'})
                mode = data['mode']
                want = 1 if mode != 'off' else 0
                with self.server.video_cc_lock:
                    if self.server.switch_state(self.server.video_cc_en_path) is None:
                        return self.reply(409, {'error': 'Closed captions are unavailable'})
                    self.server.cc_decoder.set_channel(mode)
                    self.server.push_cc_cells(force=True)
                    if want:
                        self.server.ensure_osd_thread()
                    try:
                        self.server.video_cc_en_path.write_text(f"{want}\n")
                    except OSError:
                        return self.reply(503, {'error': 'Closed captions write failed'})
                    en = self.server.switch_state(self.server.video_cc_en_path)
                    if en is None or en['requested'] != want:
                        return self.reply(503, {'error': 'Closed captions readback failed'})
                    try:
                        self.server.settings.save(cc_mode=mode)
                    except OSError:
                        return self.reply(503, {'error': 'Could not persist closed captions setting'})
                return self.reply(200, self.server.video_cc())
            if self.path == '/api/video-edge-mask':
                if (not isinstance(data, dict) or set(data) != {'mode'} or
                        type(data['mode']) is not int or data['mode'] not in EDGE_MASK_MODES):
                    return self.reply(400, {'error': 'Expected integer mode 0..3'})
                mode = data['mode']
                with self.server.video_osd_lock:
                    if self.server.edge_mask_state(self.server.video_edge_mask_path) is None:
                        return self.reply(409, {'error': 'Overscan edge mask is unavailable'})
                    try:
                        self.server.video_edge_mask_path.write_text(f"{mode}\n")
                    except OSError:
                        return self.reply(503, {'error': 'Overscan edge mask write failed'})
                    state = self.server.edge_mask_state(self.server.video_edge_mask_path)
                    if state is None or state['requested'] != mode:
                        return self.reply(503, {'error': 'Overscan edge mask readback failed'})
                    try:
                        self.server.settings.save(edge_mask=mode)
                    except OSError:
                        return self.reply(503, {'error': 'Could not persist overscan edge mask setting'})
                return self.reply(200, state)
            if self.path == '/api/video-auto-squeeze':
                if not isinstance(data, dict) or set(data) != {'enabled'} or type(data['enabled']) is not bool:
                    return self.reply(400, {'error': 'Expected a boolean enabled value'})
                want = data['enabled']
                with self.server.video_zoom_lock:
                    try:
                        self.server.settings.save(auto_squeeze=want)
                    except OSError:
                        return self.reply(503, {'error': 'Could not persist Auto-Squeeze setting'})
                    self.server._wss_manual_override = False
                    if not want and self.server._wss_auto_engaged:
                        restore_mode = self.server.settings.zoom_mode if self.server._wss_saved_zoom_mode is None else self.server._wss_saved_zoom_mode
                        cur = self.server.zoom_state(self.server.video_zoom_path)
                        if cur is not None:
                            try:
                                self.server.video_zoom_path.write_text(f"{restore_mode} {cur['vstart_requested']}\n")
                            except OSError:
                                pass
                        self.server._wss_auto_engaged = False
                        self.server._wss_saved_zoom_mode = None
                return self.reply(200, self.server.video_wss() or {'valid': False, 'auto_squeeze': want, 'auto_engaged': False})
            if self.path == '/api/video-ire0-auto':
                if not isinstance(data, dict) or set(data) != {'enabled'} or type(data['enabled']) is not bool:
                    return self.reply(400, {'error': 'Expected a boolean enabled value'})
                want = data['enabled']
                try:
                    self.server.settings.save(ire0_auto=want)
                except OSError:
                    return self.reply(503, {'error': 'Could not persist auto black-level setting'})
                with self.server.video_health_lock:
                    self.server.auto_ire0_ctrl.reset()
                if want:
                    self.server.ensure_osd_thread()
                return self.reply(200, dict(ire0_auto=want, video_health=self.server.video_health()))
            if self.path == '/api/disc-health/reset':
                if not isinstance(data, dict) or data:
                    return self.reply(400, {'error': 'Expected empty JSON object'})
                self.server.disc_health.reset()
                return self.reply(200, self.server.disc_health.summary())
            if self.path == '/api/video-deint/reset':
                if not isinstance(data, dict) or data:
                    return self.reply(400, {'error': 'Expected empty JSON object'})
                path = self.server.video_deint_path
                with self.server.video_deint_lock:
                    if self.server.deint_state(path) is None:
                        return self.reply(409, {'error': 'Deinterlacer telemetry is unavailable'})
                    try:
                        path.write_text('0\n')
                    except OSError:
                        return self.reply(503, {'error': 'Deinterlacer counter reset failed'})
                    state = self.server.deint_state(path)
                if state is None:
                    return self.reply(503, {'error': 'Deinterlacer status readback failed'})
                return self.reply(200, state)
            if self.path == '/api/video-dnr':
                keys = set(data) if isinstance(data, dict) else set()
                allowed_keys = {'y_mode', 'c_mode', 'dehalo_mode', 'rf_mtf_mode', 'ire0_mode'}
                if (not isinstance(data, dict) or not {'y_mode', 'c_mode'}.issubset(keys) or not keys.issubset(allowed_keys) or
                        type(data['y_mode']) is not int or type(data['c_mode']) is not int or
                        data['y_mode'] not in (0, 1, 2, 3) or data['c_mode'] not in (0, 1, 2, 3) or
                        ('dehalo_mode' in data and (type(data['dehalo_mode']) is not int or data['dehalo_mode'] not in (0, 1, 2, 3))) or
                        ('rf_mtf_mode' in data and (type(data['rf_mtf_mode']) is not int or data['rf_mtf_mode'] not in (0, 1))) or
                        ('ire0_mode' in data and (type(data['ire0_mode']) is not int or data['ire0_mode'] not in (0, 1)))):
                    return self.reply(400, {'error': 'Expected y_mode, c_mode (0..3), optional dehalo_mode (0..3), rf_mtf_mode (0..1), ire0_mode (0..1)'})
                path = self.server.video_dnr_path
                with self.server.video_dnr_lock:
                    cur = self.server.dnr_state(path)
                    if cur is None:
                        return self.reply(409, {'error': 'Noise reduction control is unavailable'})
                    dh_mode = data.get('dehalo_mode', cur['dehalo_requested'])
                    mtf_mode = data.get('rf_mtf_mode', cur['rf_mtf_requested'])
                    ire0_mode = data.get('ire0_mode', cur['ire0_requested'])
                    try:
                        path.write_text(f"{data['y_mode']} {data['c_mode']} {dh_mode} {mtf_mode} {ire0_mode}\n")
                    except OSError:
                        return self.reply(503, {'error': 'Noise reduction write failed'})
                    state = self.server.dnr_state(path)
                    if (state is None or state['y_requested'] != data['y_mode'] or
                            state['c_requested'] != data['c_mode'] or
                            state['dehalo_requested'] != dh_mode or
                            state['rf_mtf_requested'] != mtf_mode or
                            state['ire0_requested'] != ire0_mode):
                        return self.reply(503, {'error': 'Noise reduction readback failed'})
                    try:
                        save_dnr = dict(dnr_y=data['y_mode'], dnr_c=data['c_mode'],
                                        dehalo=dh_mode, rf_mtf=mtf_mode, ire0=ire0_mode)
                        if 'ire0_mode' in data:
                            save_dnr['ire0_auto'] = False
                            with self.server.video_health_lock:
                                self.server.auto_ire0_ctrl.reset()
                        self.server.settings.save(**save_dnr)
                    except OSError:
                        return self.reply(503, {'error': 'Could not persist noise reduction'})
                return self.reply(200, state)
            if self.path == '/api/video-cti':
                if (not isinstance(data, dict) or set(data) != {'cti_mode'} or
                        type(data['cti_mode']) is not int or data['cti_mode'] not in DNR_MODES):
                    return self.reply(400, {'error': 'Expected cti_mode 0..3'})
                cti_m = data['cti_mode']
                path = self.server.video_cti_path
                with self.server.video_cti_lock:
                    if self.server.cti_state(path) is None:
                        return self.reply(409, {'error': 'Chroma edge control is unavailable'})
                    try:
                        path.write_text(f"{cti_m}\n")
                    except OSError:
                        return self.reply(503, {'error': 'Chroma edge write failed'})
                    state = self.server.cti_state(path)
                    if state is None or state['requested'] != cti_m:
                        return self.reply(503, {'error': 'Chroma edge readback failed'})
                    try:
                        self.server.settings.save(cti=cti_m)
                    except OSError:
                        return self.reply(503, {'error': 'Could not persist chroma edge setting'})
                return self.reply(200, state)
            if self.path == '/api/video-rf-eq':
                if (not isinstance(data, dict) or set(data) != {'mode'} or
                        data['mode'] not in RF_EQ_MODES):
                    return self.reply(400, {'error': 'Expected mode off or auto'})
                want_mode = data['mode']
                path = self.server.video_rf_eq_path
                with self.server.video_rf_eq_lock:
                    try:
                        parse_video_rf_eq_sysfs(path.read_text())
                    except (OSError, ValueError):
                        return self.reply(409, {'error': 'RF dispersion EQ is unavailable'})
                    try:
                        self.server.settings.save(rf_eq=want_mode)
                    except OSError:
                        return self.reply(503, {'error': 'Could not persist RF dispersion EQ setting'})
                    self.server.rf_eq_ctrl.reset()
                    if want_mode == 'off':
                        try:
                            path.write_text('0\n')
                        except OSError:
                            return self.reply(503, {'error': 'RF dispersion EQ write failed'})
                    else:
                        self.server._rf_eq_step_locked()
                        self.server.ensure_rf_eq_thread()
                state = self.server.video_rf_eq()
                if state is None:
                    return self.reply(503, {'error': 'RF dispersion EQ readback failed'})
                return self.reply(200, state)
            if self.path == '/api/video-fm-wb':
                if (not isinstance(data, dict) or set(data) != {'fm_wb_mode'} or
                        type(data['fm_wb_mode']) is not int or data['fm_wb_mode'] not in FM_WB_MODES):
                    return self.reply(400, {'error': 'Expected fm_wb_mode 0 or 1'})
                wb_m = data['fm_wb_mode']
                path = self.server.video_fm_wb_path
                with self.server.video_fm_wb_lock:
                    if self.server.switch_state(path) is None:
                        return self.reply(409, {'error': 'FM bandwidth control is unavailable'})
                    try:
                        path.write_text(f"{wb_m}\n")
                    except OSError:
                        return self.reply(503, {'error': 'FM bandwidth write failed'})
                    state = self.server.switch_state(path)
                    if state is None or state['requested'] != wb_m:
                        return self.reply(503, {'error': 'FM bandwidth readback failed'})
                    try:
                        self.server.settings.save(fm_wb=wb_m)
                    except OSError:
                        return self.reply(503, {'error': 'Could not persist FM bandwidth setting'})
                return self.reply(200, state)
            if self.path == '/api/video-phase2':
                flag_keys = ('rfsic', 'yc_align', 'asym_iq', 'cfl', 'b5_wiener')
                allowed_keys = set(flag_keys) | {'b5_slope'}
                if (not isinstance(data, dict) or not data or not set(data).issubset(allowed_keys) or
                        any(k in data and (type(data[k]) is not int or data[k] not in PHASE2_MODES) for k in flag_keys) or
                        ('b5_slope' in data and (type(data['b5_slope']) is not int or not 0 <= data['b5_slope'] <= 15))):
                    return self.reply(400, {'error': 'Expected Phase 2 flag(s) 0..1 and/or b5_slope 0..15'})
                path = self.server.video_phase2_path
                with self.server.video_phase2_lock:
                    cur = self.server.phase2_state(path)
                    if cur is None:
                        return self.reply(409, {'error': 'Phase 2 PQ controls are unavailable'})
                    rfsic = data.get('rfsic', self.server.settings.rfsic)
                    yc_align = data.get('yc_align', self.server.settings.yc_align)
                    asym_iq = data.get('asym_iq', self.server.settings.asym_iq)
                    cfl = data.get('cfl', self.server.settings.cfl)
                    b5_wiener = data.get('b5_wiener', self.server.settings.b5_wiener)
                    if 'b5_slope' in data:
                        slope = data['b5_slope']
                    else:
                        slope = self.server._p2_last_slope
                        if b5_wiener == 1:
                            try:
                                tel = parse_video_rf_eq_sysfs(self.server.video_rf_eq_path.read_text())
                                if tel.valid:
                                    slope = rho_db_to_b5_slope(tel.rho_db)
                            except (OSError, ValueError):
                                pass
                    try:
                        path.write_text(f"{rfsic} {yc_align} {asym_iq} {cfl} {b5_wiener} {slope}\n")
                    except OSError:
                        return self.reply(503, {'error': 'Phase 2 PQ write failed'})
                    state = self.server.phase2_state(path)
                    if (state is None or state['rfsic'] != rfsic or state['yc_align'] != yc_align or
                            state['asym_iq'] != asym_iq or state['cfl'] != cfl or
                            state['b5_wiener'] != b5_wiener or state['b5_slope'] != slope):
                        return self.reply(503, {'error': 'Phase 2 PQ readback failed'})
                    self.server._p2_last_slope = slope
                    try:
                        self.server.settings.save(rfsic=rfsic, yc_align=yc_align, asym_iq=asym_iq,
                                                  cfl=cfl, b5_wiener=b5_wiener)
                    except OSError:
                        return self.reply(503, {'error': 'Could not persist Phase 2 PQ settings'})
                if b5_wiener == 1:
                    self.server.ensure_rf_eq_thread()
                return self.reply(200, state)
            if self.path == '/api/video-preset':
                if (not isinstance(data, dict) or set(data) != {'preset'} or
                        type(data['preset']) is not str or data['preset'] not in PICTURE_PRESETS):
                    return self.reply(400, {'error': 'Expected preset default, noisy_clv, animation, or raw'})
                name = data['preset']
                p = PICTURE_PRESETS[name]
                save_kwargs = {}
                with self.server.video_dnr_lock:
                    cur_dnr = self.server.dnr_state(self.server.video_dnr_path)
                    if cur_dnr is None:
                        return self.reply(409, {'error': 'Picture preset controls are unavailable'})
                    ire0_mode = cur_dnr['ire0_requested']
                    try:
                        self.server.video_dnr_path.write_text(
                            f"{p['dnr_y']} {p['dnr_c']} {p['dehalo']} {p['rf_mtf']} {ire0_mode}\n"
                        )
                    except OSError:
                        return self.reply(503, {'error': 'Preset DNR write failed'})
                    dnr_st = self.server.dnr_state(self.server.video_dnr_path)
                if (dnr_st is None or dnr_st['y_requested'] != p['dnr_y'] or
                        dnr_st['c_requested'] != p['dnr_c'] or
                        dnr_st['dehalo_requested'] != p['dehalo'] or
                        dnr_st['rf_mtf_requested'] != p['rf_mtf'] or
                        dnr_st['ire0_requested'] != ire0_mode):
                    return self.reply(503, {'error': 'Preset DNR readback failed'})
                save_kwargs.update(dnr_y=p['dnr_y'], dnr_c=p['dnr_c'], dehalo=p['dehalo'],
                                   rf_mtf=p['rf_mtf'], ire0=ire0_mode)
                cti_st = None
                with self.server.video_cti_lock:
                    if self.server.cti_state(self.server.video_cti_path) is not None:
                        try:
                            self.server.video_cti_path.write_text(f"{p['cti']}\n")
                        except OSError:
                            return self.reply(503, {'error': 'Preset CTI write failed'})
                        cti_st = self.server.cti_state(self.server.video_cti_path)
                        if cti_st is None or cti_st['requested'] != p['cti']:
                            return self.reply(503, {'error': 'Preset CTI readback failed'})
                        save_kwargs['cti'] = p['cti']
                fm_wb_st = None
                with self.server.video_fm_wb_lock:
                    if self.server.switch_state(self.server.video_fm_wb_path) is not None:
                        try:
                            self.server.video_fm_wb_path.write_text(f"{p['fm_wb']}\n")
                        except OSError:
                            return self.reply(503, {'error': 'Preset FM bandwidth write failed'})
                        fm_wb_st = self.server.switch_state(self.server.video_fm_wb_path)
                        if fm_wb_st is None or fm_wb_st['requested'] != p['fm_wb']:
                            return self.reply(503, {'error': 'Preset FM bandwidth readback failed'})
                        save_kwargs['fm_wb'] = p['fm_wb']
                rf_eq_avail = False
                with self.server.video_rf_eq_lock:
                    try:
                        parse_video_rf_eq_sysfs(self.server.video_rf_eq_path.read_text())
                        rf_eq_avail = True
                    except (OSError, ValueError):
                        rf_eq_avail = False
                    if rf_eq_avail:
                        save_kwargs['rf_eq'] = p['rf_eq']
                p2_st = None
                with self.server.video_phase2_lock:
                    if self.server.phase2_state(self.server.video_phase2_path) is not None:
                        slope = self.server._p2_last_slope
                        if p['b5_wiener'] == 1:
                            try:
                                tel = parse_video_rf_eq_sysfs(self.server.video_rf_eq_path.read_text())
                                if tel.valid:
                                    slope = rho_db_to_b5_slope(tel.rho_db)
                            except (OSError, ValueError):
                                pass
                        try:
                            self.server.video_phase2_path.write_text(
                                f"{p['rfsic']} {p['yc_align']} {p['asym_iq']} {p['cfl']} {p['b5_wiener']} {slope}\n"
                            )
                        except OSError:
                            return self.reply(503, {'error': 'Preset Advanced PQ write failed'})
                        p2_st = self.server.phase2_state(self.server.video_phase2_path)
                        if (p2_st is None or p2_st['rfsic'] != p['rfsic'] or
                                p2_st['yc_align'] != p['yc_align'] or p2_st['asym_iq'] != p['asym_iq'] or
                                p2_st['cfl'] != p['cfl'] or p2_st['b5_wiener'] != p['b5_wiener']):
                            return self.reply(503, {'error': 'Preset Advanced PQ readback failed'})
                        self.server._p2_last_slope = slope
                        save_kwargs.update(rfsic=p['rfsic'], yc_align=p['yc_align'],
                                           asym_iq=p['asym_iq'], cfl=p['cfl'], b5_wiener=p['b5_wiener'])
                    try:
                        self.server.settings.save(**save_kwargs)
                    except OSError:
                        return self.reply(503, {'error': 'Could not persist picture preset'})
                rf_eq_st = None
                if rf_eq_avail:
                    with self.server.video_rf_eq_lock:
                        self.server.rf_eq_ctrl.reset()
                        if p['rf_eq'] == 'off':
                            try:
                                self.server.video_rf_eq_path.write_text('0\n')
                            except OSError:
                                return self.reply(503, {'error': 'Preset RF dispersion EQ write failed'})
                        else:
                            self.server._rf_eq_step_locked()
                            self.server.ensure_rf_eq_thread()
                    rf_eq_st = self.server.video_rf_eq()
                if p2_st is not None and p['b5_wiener'] == 1:
                    self.server.ensure_rf_eq_thread()
                return self.reply(200, dict(
                    preset=name,
                    video_dnr=dnr_st,
                    video_cti=cti_st,
                    video_rf_eq=rf_eq_st,
                    video_fm_wb=fm_wb_st,
                    video_phase2=p2_st,
                ))
            if self.path == '/api/rf-correction':
                if not isinstance(data, dict) or set(data) != {'enabled'} or type(data['enabled']) is not bool:
                    return self.reply(400, {'error': 'Expected a boolean enabled value'})
                path = self.server.rf_correction_path
                with self.server.rf_correction_lock:
                    if self.server.switch_state(path) is None:
                        return self.reply(409, {'error': 'RF picture correction is unavailable'})
                    try:
                        path.write_text('1\n' if data['enabled'] else '0\n')
                    except OSError:
                        return self.reply(503, {'error': 'RF correction write failed'})
                    state = self.server.switch_state(path)
                if state is None or state['requested'] != data['enabled']:
                    return self.reply(503, {'error': 'RF correction readback failed'})
                return self.reply(200, state)
            if self.path == '/api/ethadc':
                if self.server.ethadc is None:
                    return self.reply(404, {"error": "ETHADC control unavailable."})
                try:
                    result = self.server.ethadc.apply(data)
                except ValueError as error:
                    return self.reply(400, {"error": str(error)})
                except (OSError, subprocess.SubprocessError, KeyError):
                    return self.reply(503, {"error": "Could not apply ETHADC settings. Check the sender service."})
                return self.reply(200, result)
            if self.path == '/api/ac3-output':
                if not isinstance(data, dict) or set(data) != {'ac3_output'} or data['ac3_output'] not in AC3_OUTPUTS:
                    return self.reply(400, {'error': 'Expected stereo or bitstream'})
                try:
                    self.server.settings.save(ac3_output=data['ac3_output'])
                except OSError:
                    return self.reply(503, {'error': 'Could not persist AC-3 output mode'})
                return self.reply(200, self.server.settings.status())
            if self.path == '/api/dts-output':
                if not isinstance(data, dict) or set(data) != {'dts_output'} or data['dts_output'] not in DTS_OUTPUTS:
                    return self.reply(400, {'error': 'Expected stereo or bitstream'})
                try:
                    self.server.settings.save(dts_output=data['dts_output'])
                except OSError:
                    return self.reply(503, {'error': 'Could not persist DTS output mode'})
                return self.reply(200, self.server.settings.status())
            if self.path == '/api/video-zoom':
                allowed = {'mode', 'vstart'}
                if (not isinstance(data, dict) or not data or not set(data).issubset(allowed) or
                        ('mode' in data and (type(data['mode']) is not int or data['mode'] not in ZOOM_MODES)) or
                        ('vstart' in data and (type(data['vstart']) is not int or not (ZOOM_VSTART_MIN <= data['vstart'] <= ZOOM_VSTART_MAX)))):
                    return self.reply(400, {'error': 'Expected mode (0..2) and/or vstart (0..120)'})
                path = self.server.video_zoom_path
                with self.server.video_zoom_lock:
                    cur = self.server.zoom_state(path)
                    if cur is None:
                        return self.reply(409, {'error': 'Display zoom control is unavailable'})
                    mode = data.get('mode', cur['mode_requested'])
                    vstart = data.get('vstart', cur['vstart_requested'])
                    try:
                        path.write_text(f"{mode} {vstart}\n")
                    except OSError:
                        return self.reply(503, {'error': 'Display zoom write failed'})
                    state = self.server.zoom_state(path)
                    if state is None or state['mode_requested'] != mode or state['vstart_requested'] != vstart:
                        return self.reply(503, {'error': 'Display zoom readback failed'})
                    try:
                        self.server.settings.save(zoom_mode=mode, zoom_vstart=vstart)
                    except OSError:
                        return self.reply(503, {'error': 'Could not persist display zoom setting'})
                    self.server._wss_auto_engaged = False
                    self.server._wss_saved_zoom_mode = None
                    self.server._wss_squeeze_hits = 0
                    wss_sq = bool(self.server._wss_last and self.server._wss_last.get('valid') and self.server._wss_last.get('is_squeeze'))
                    self.server._wss_manual_override = bool(wss_sq and mode != 2)
                return self.reply(200, state)
            if self.path == '/api/analog-channel':
                if not isinstance(data, dict) or set(data) != {'analog_channel'} or data['analog_channel'] not in ANALOG_CHANNELS:
                    return self.reply(400, {'error': 'Expected stereo, left, or right'})
                try:
                    self.server.settings.save(analog_channel=data['analog_channel'])
                except OSError:
                    return self.reply(503, {'error': 'Could not persist analog channel setting'})
                self.server.write_audio_ctrl()
                return self.reply(200, self.server.settings.status())
            if self.path == '/api/lip-sync':
                if (not isinstance(data, dict) or set(data) != {'lip_sync_ms'} or
                        type(data['lip_sync_ms']) is not int or
                        not (LIP_SYNC_MIN_MS <= data['lip_sync_ms'] <= LIP_SYNC_MAX_MS)):
                    return self.reply(400, {'error': f'Expected integer lip_sync_ms {LIP_SYNC_MIN_MS}..{LIP_SYNC_MAX_MS}'})
                try:
                    self.server.settings.save(lip_sync_ms=data['lip_sync_ms'])
                except OSError:
                    return self.reply(503, {'error': 'Could not persist lip-sync setting'})
                self.server.write_audio_ctrl()
                return self.reply(200, self.server.settings.status())
            if self.path == '/api/analog-cx':
                if not isinstance(data, dict) or set(data) != {'analog_cx'} or data['analog_cx'] not in ANALOG_CX_MODES:
                    return self.reply(400, {'error': 'Expected auto, on, or off'})
                try:
                    self.server.settings.save(analog_cx=data['analog_cx'])
                except OSError:
                    return self.reply(503, {'error': 'Could not persist analog CX mode'})
                return self.reply(200, self.server.settings.status())
            if self.path == '/api/resampler':
                if not isinstance(data, dict) or set(data) not in ({'resampler'}, {'analog_resampler'}) or next(iter(data.values())) not in RESAMPLERS:
                    return self.reply(400, {'error': 'Expected best, medium or cubic'})
                try:
                    self.server.settings.save(**data)
                except OSError:
                    return self.reply(503, {'error': 'Could not persist resampler'})
                return self.reply(200, self.server.settings.status())
            if self.path == '/api/video-rate':
                if not isinstance(data, dict) or set(data) != {'field_rate'} or type(data['field_rate']) is not int or data['field_rate'] not in (0, 1):
                    return self.reply(400, {'error': 'Expected field_rate 0 or 1'})
                with self.server.video_rate_lock:
                    if self.server.video_rate() is None:
                        return self.reply(409, {'error': 'HDMI rate selection is unavailable'})
                    try:
                        self.server.video_rate_path.write_text(str(data['field_rate']) + '\n')
                    except OSError:
                        return self.reply(503, {'error': 'HDMI rate write failed'})
                    state = self.server.video_rate()
                if state is None or state['requested'] != data['field_rate']:
                    return self.reply(503, {'error': 'HDMI rate readback failed'})
                return self.reply(200, state)
            if self.path.startswith('/api/rf/'):
                expected = {'id'} if self.path.endswith('/discard') else set()
                if not isinstance(data, dict) or set(data) != expected:
                    raise ValueError()
                if self.server.capture is None:
                    return self.reply(503, {'error': 'RF capture is not enabled'})
                try:
                    if expected:
                        self.server.capture.discard(data['id'])
                    else:
                        if not self.server.capture_status()['can_capture']:
                            return self.reply(409, {'error': 'Recorder is busy or live ADC is not active'})
                        self.server.capture.start()
                    return self.reply(202, self.server.capture_status())
                except (ValueError, OSError) as error:
                    return self.reply(409, {'error': str(error)})
            if not isinstance(data, dict) or set(data) != {"preference"} or data["preference"] not in PREFERENCES:
                return self.reply(400, {"error": "Expected auto, digital, analog, ac3, or dts preference"})
        except (ValueError, TypeError, UnicodeError):
            return self.reply(400, {"error": "Invalid JSON request"})
        try:
            self.server.settings.save(data["preference"])
        except OSError:
            return self.reply(503, {"error": "Could not persist settings"})
        self.reply(200, self.server.settings.status())

    def log_message(self, fmt, *args):
        pass

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8080)
    parser.add_argument("--settings", type=Path, required=True)
    parser.add_argument("--runtime", type=Path, help="Playback owner status file")
    parser.add_argument('--rf-capture-dir', type=Path, help='Enable one retained RF recording in this directory')
    parser.add_argument('--rf-capture-client', type=Path, default=Path('/run/endgame-efm/snapshot-capture'))
    parser.add_argument("--tls-cert", type=Path)
    parser.add_argument("--tls-key", type=Path)
    parser.add_argument("--tls-name", action="append", default=[], help="Additional dashboard hostname accepted over HTTPS")
    parser.add_argument("--ethadc-settings", type=Path, help="Persistent ETHADC service configuration")
    args = parser.parse_args()
    if bool(args.tls_cert) != bool(args.tls_key) or (args.tls_name and not args.tls_cert):
        parser.error("HTTPS requires both --tls-cert and --tls-key")
    capture = None
    if args.rf_capture_dir:
        from hps.rf_snapshot import Capture
        capture = Capture(args.rf_capture_dir, args.rf_capture_client)
    with Server((args.bind, args.port), Settings(args.settings, args.runtime), capture) as server:
        if args.ethadc_settings:
            from hps.ethadc_control import EthadcControl
            server.ethadc = EthadcControl(args.ethadc_settings)
        if args.tls_cert:
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.minimum_version = ssl.TLSVersion.TLSv1_2
            context.load_cert_chain(args.tls_cert, args.tls_key)
            server.tls_context = context
            server.tls_names = {name.lower() for name in args.tls_name}
        scheme = "https" if args.tls_cert else "http"
        print(f"Audio settings: {scheme}://{args.bind}:{server.server_port} (playback status enabled if configured)", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass

if __name__ == "__main__":
    main()
