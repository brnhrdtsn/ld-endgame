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
from hps.teletext_decoder import TTX_MODES, TeletextDecoder
from hps.disc_health import AutoIre0Controller, DiscHealthLogger, parse_video_health_sysfs
from hps.osd_renderer import render_osd_payload
from hps.rf_diagnostics import capture_live_rf_diagnostics
from hps.rf_eq_solver import RfEqAutoController, parse_video_rf_eq_sysfs, rho_db_to_b5_slope
from hps.rf_standard_detect import AutoStandardController, probe_live_rf_standard
from hps.vbi_decoder import parse_vbi_sysfs, parse_wss_sysfs
from hps.fpga_core import (
    DEFAULT_ACTIVE_FILE, DEFAULT_CORE_FILE, DEFAULT_FIRMWARE_DIR, DEFAULT_SWITCH_SCRIPT,
    LiveSwitchError, core_status, is_ntsc_core, is_pal_core, switch_core_live,
    validate_core_target, write_selected_core,
)
from hps.video_loops import (
    DIRECT480_ASPECT_MODES, DIRECT480_HMODES, DIRECT480_SCAN_MODES,
    DNR_MODES, DOC_MODES, EDGE_MASK_MODES, PAL_OUTPUT_MODES, PAL_SD_VSTART_BASE,
    PAL_ZOOM_VSTART_DEFAULT, PAL_ZOOM_VSTART_MAX,
    ZOOM_MODES, ZOOM_VSTART_DEFAULT, ZOOM_VSTART_MAX, ZOOM_VSTART_MIN,
    VideoHardwareMixin, detect_local_ipv4, format_web_address, parse_video_snapshot,
)
from hps.web_assets import JS, PAGE

PREFERENCES = ("auto", *SOURCES)
RESAMPLERS = ("best", "medium", "cubic")
AC3_OUTPUTS = ("stereo", "bitstream")
DTS_OUTPUTS = ("stereo", "bitstream")
ANALOG_CX_MODES = ("auto", "on", "off")
ANALOG_CHANNELS = ("stereo", "left", "right")
LIP_SYNC_MIN_MS = -40
LIP_SYNC_MAX_MS = 150
RF_MTF_MODES = (0, 1)
IRE0_MODES = (0, 1)
RF_EQ_MODES = ("off", "auto")
FM_WB_MODES = (0, 1)
PHASE2_MODES = (0, 1)
PICTURE_PRESETS = {
    "default": dict(
        dnr_y=1, dnr_c=2, dehalo=3, cti=2, doc_mode=1, rf_mtf=0,
        rf_eq="auto", fm_wb=1,
        rfsic=1, yc_align=1, asym_iq=1, cfl=1, b5_wiener=1,
    ),
    "noisy_clv": dict(
        dnr_y=2, dnr_c=3, dehalo=3, cti=2, doc_mode=2, rf_mtf=1,
        rf_eq="auto", fm_wb=0,
        rfsic=1, yc_align=1, asym_iq=1, cfl=1, b5_wiener=1,
    ),
    "animation": dict(
        dnr_y=1, dnr_c=2, dehalo=2, cti=3, doc_mode=1, rf_mtf=0,
        rf_eq="auto", fm_wb=1,
        rfsic=1, yc_align=1, asym_iq=1, cfl=1, b5_wiener=1,
    ),
    "raw": dict(
        dnr_y=0, dnr_c=0, dehalo=0, cti=0, doc_mode=0, rf_mtf=0,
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
    if source == "dts" or (source == "ac3" and getattr(settings, "ac3_output", "stereo") == "bitstream"):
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
        self.zoom_vstart_pal = PAL_ZOOM_VSTART_DEFAULT
        self.direct480_scan = 0
        self.direct480_hmode = 0
        self.direct480_aspect = 0
        self.pal_output = "720p"
        self.pal_sd_hmode = 0
        self.pal_sd_aspect = 0
        self.dnr_y = 0
        self.dnr_c = 0
        self.dehalo = 0
        self.cti = 0
        self.doc_mode = 1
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
        self.ttx_mode = "off"
        self.auto_squeeze = True
        self.edge_mask = 0
        self.auto_detect_standard = True
        self.preferred_ntsc_core = "ntsc"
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
            self.zoom_vstart_pal = data.get("zoom_vstart_pal", PAL_ZOOM_VSTART_DEFAULT)
            self.direct480_scan = data.get("direct480_scan", 0)
            self.direct480_hmode = data.get("direct480_hmode", 0)
            self.direct480_aspect = data.get("direct480_aspect", 0)
            self.pal_output = data.get("pal_output", "720p")
            self.pal_sd_hmode = data.get("pal_sd_hmode", 0)
            self.pal_sd_aspect = data.get("pal_sd_aspect", 0)
            self.dnr_y = data.get("dnr_y", 0)
            self.dnr_c = data.get("dnr_c", 0)
            self.dehalo = data.get("dehalo", 0)
            self.cti = data.get("cti", 0)
            self.doc_mode = data.get("doc_mode", 1)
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
            self.ttx_mode = data.get("ttx_mode", "off")
            self.auto_squeeze = data.get("auto_squeeze", True)
            self.edge_mask = data.get("edge_mask", 0)
            self.auto_detect_standard = data.get("auto_detect_standard", True)
            self.preferred_ntsc_core = data.get("preferred_ntsc_core", "ntsc")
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
            if type(self.zoom_vstart_pal) is not int or not (ZOOM_VSTART_MIN <= self.zoom_vstart_pal <= PAL_ZOOM_VSTART_MAX):
                raise ValueError("Invalid saved PAL zoom vertical offset")
            if type(self.direct480_scan) is not int or self.direct480_scan not in DIRECT480_SCAN_MODES:
                raise ValueError("Invalid saved direct480 scan mode")
            if type(self.direct480_hmode) is not int or self.direct480_hmode not in DIRECT480_HMODES:
                raise ValueError("Invalid saved direct480 horizontal mode")
            if type(self.direct480_aspect) is not int or self.direct480_aspect not in DIRECT480_ASPECT_MODES:
                raise ValueError("Invalid saved direct480 aspect mode")
            if self.pal_output not in PAL_OUTPUT_MODES:
                raise ValueError("Invalid saved PAL output mode")
            if type(self.pal_sd_hmode) is not int or self.pal_sd_hmode not in DIRECT480_HMODES:
                raise ValueError("Invalid saved PAL SD horizontal mode")
            if type(self.pal_sd_aspect) is not int or self.pal_sd_aspect not in DIRECT480_ASPECT_MODES:
                raise ValueError("Invalid saved PAL SD aspect mode")
            if type(self.dnr_y) is not int or self.dnr_y not in DNR_MODES:
                raise ValueError("Invalid saved luma DNR mode")
            if type(self.dnr_c) is not int or self.dnr_c not in DNR_MODES:
                raise ValueError("Invalid saved chroma DNR mode")
            if type(self.dehalo) is not int or self.dehalo not in DNR_MODES:
                raise ValueError("Invalid saved de-halo mode")
            if type(self.cti) is not int or self.cti not in DNR_MODES:
                raise ValueError("Invalid saved CTI mode")
            if type(self.doc_mode) is not int or self.doc_mode not in DOC_MODES:
                raise ValueError("Invalid saved DOC mode")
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
            if self.ttx_mode not in TTX_MODES:
                raise ValueError("Invalid saved teletext mode")
            if type(self.auto_squeeze) is not bool:
                raise ValueError("Invalid saved auto-squeeze mode")
            if type(self.edge_mask) is not int or self.edge_mask not in EDGE_MASK_MODES:
                raise ValueError("Invalid saved overscan edge mask mode")
            if type(self.auto_detect_standard) is not bool:
                raise ValueError("Invalid saved auto-detect standard mode")
            if self.preferred_ntsc_core not in ("ntsc", "direct480"):
                raise ValueError("Invalid saved preferred NTSC core")

    def save(self, preference=None, *, resampler=None, analog_resampler=None, ac3_output=None, dts_output=None, analog_cx=None, analog_channel=None, lip_sync_ms=None, zoom_mode=None, zoom_vstart=None, zoom_vstart_pal=None, direct480_scan=None, direct480_hmode=None, direct480_aspect=None, pal_output=None, pal_sd_hmode=None, pal_sd_aspect=None, dnr_y=None, dnr_c=None, dehalo=None, cti=None, doc_mode=None, rf_mtf=None, ire0=None, ire0_auto=None, rf_eq=None, fm_wb=None, rfsic=None, yc_align=None, asym_iq=None, cfl=None, b5_wiener=None, osd=None, cc_mode=None, ttx_mode=None, auto_squeeze=None, edge_mask=None, auto_detect_standard=None, preferred_ntsc_core=None):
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
        if zoom_vstart_pal is not None and (type(zoom_vstart_pal) is not int or not (ZOOM_VSTART_MIN <= zoom_vstart_pal <= PAL_ZOOM_VSTART_MAX)):
            raise ValueError("Unknown PAL zoom vertical offset")
        if direct480_scan is not None and (type(direct480_scan) is not int or direct480_scan not in DIRECT480_SCAN_MODES):
            raise ValueError("Unknown direct480 scan mode")
        if direct480_hmode is not None and (type(direct480_hmode) is not int or direct480_hmode not in DIRECT480_HMODES):
            raise ValueError("Unknown direct480 horizontal mode")
        if direct480_aspect is not None and (type(direct480_aspect) is not int or direct480_aspect not in DIRECT480_ASPECT_MODES):
            raise ValueError("Unknown direct480 aspect mode")
        if pal_output is not None and pal_output not in PAL_OUTPUT_MODES:
            raise ValueError("Unknown PAL output mode")
        if pal_sd_hmode is not None and (type(pal_sd_hmode) is not int or pal_sd_hmode not in DIRECT480_HMODES):
            raise ValueError("Unknown PAL SD horizontal mode")
        if pal_sd_aspect is not None and (type(pal_sd_aspect) is not int or pal_sd_aspect not in DIRECT480_ASPECT_MODES):
            raise ValueError("Unknown PAL SD aspect mode")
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
        if doc_mode is not None and (type(doc_mode) is not int or doc_mode not in DOC_MODES):
            raise ValueError("Unknown DOC mode")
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
        if ttx_mode is not None and ttx_mode not in TTX_MODES:
            raise ValueError("Unknown teletext mode")
        if auto_squeeze is not None and type(auto_squeeze) is not bool:
            raise ValueError("Unknown auto-squeeze mode")
        if edge_mask is not None and (type(edge_mask) is not int or edge_mask not in EDGE_MASK_MODES):
            raise ValueError("Unknown overscan edge mask mode")
        if auto_detect_standard is not None and type(auto_detect_standard) is not bool:
            raise ValueError("Unknown auto-detect standard mode")
        if preferred_ntsc_core is not None and preferred_ntsc_core not in ("ntsc", "direct480"):
            raise ValueError("Unknown preferred NTSC core")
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
            zoom_vstart_pal = self.zoom_vstart_pal if zoom_vstart_pal is None else zoom_vstart_pal
            direct480_scan = self.direct480_scan if direct480_scan is None else direct480_scan
            direct480_hmode = self.direct480_hmode if direct480_hmode is None else direct480_hmode
            direct480_aspect = self.direct480_aspect if direct480_aspect is None else direct480_aspect
            pal_output = self.pal_output if pal_output is None else pal_output
            pal_sd_hmode = self.pal_sd_hmode if pal_sd_hmode is None else pal_sd_hmode
            pal_sd_aspect = self.pal_sd_aspect if pal_sd_aspect is None else pal_sd_aspect
            dnr_y = self.dnr_y if dnr_y is None else dnr_y
            dnr_c = self.dnr_c if dnr_c is None else dnr_c
            dehalo = self.dehalo if dehalo is None else dehalo
            cti = self.cti if cti is None else cti
            doc_mode = self.doc_mode if doc_mode is None else doc_mode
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
            ttx_mode = self.ttx_mode if ttx_mode is None else ttx_mode
            auto_squeeze = self.auto_squeeze if auto_squeeze is None else auto_squeeze
            edge_mask = self.edge_mask if edge_mask is None else edge_mask
            auto_detect_standard = self.auto_detect_standard if auto_detect_standard is None else auto_detect_standard
            preferred_ntsc_core = self.preferred_ntsc_core if preferred_ntsc_core is None else preferred_ntsc_core
            self.path.parent.mkdir(parents=True, exist_ok=True)
            temporary = self.path.with_name(self.path.name + ".tmp")
            try:
                with temporary.open("w", encoding="utf-8") as f:
                    json.dump(dict(version=1, preference=preference, resampler=resampler,
                                   analog_resampler=analog_resampler, ac3_output=ac3_output,
                                   dts_output=dts_output, analog_cx=analog_cx,
                                   analog_channel=analog_channel, lip_sync_ms=lip_sync_ms,
                                   zoom_mode=zoom_mode, zoom_vstart=zoom_vstart, zoom_vstart_pal=zoom_vstart_pal,
                                   direct480_scan=direct480_scan, direct480_hmode=direct480_hmode,
                                   direct480_aspect=direct480_aspect,
                                   pal_output=pal_output, pal_sd_hmode=pal_sd_hmode, pal_sd_aspect=pal_sd_aspect,
                                   dnr_y=dnr_y, dnr_c=dnr_c, dehalo=dehalo, cti=cti, doc_mode=doc_mode,
                                   rf_mtf=rf_mtf, ire0=ire0, ire0_auto=ire0_auto, rf_eq=rf_eq, fm_wb=fm_wb,
                                   rfsic=rfsic, yc_align=yc_align, asym_iq=asym_iq,
                                   cfl=cfl, b5_wiener=b5_wiener, osd=osd,
                                   cc_mode=cc_mode, ttx_mode=ttx_mode, auto_squeeze=auto_squeeze,
                                   edge_mask=edge_mask, auto_detect_standard=auto_detect_standard,
                                   preferred_ntsc_core=preferred_ntsc_core), f)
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
            self.zoom_vstart_pal = zoom_vstart_pal
            self.direct480_scan = direct480_scan
            self.direct480_hmode = direct480_hmode
            self.direct480_aspect = direct480_aspect
            self.pal_output = pal_output
            self.pal_sd_hmode = pal_sd_hmode
            self.pal_sd_aspect = pal_sd_aspect
            self.dnr_y = dnr_y
            self.dnr_c = dnr_c
            self.dehalo = dehalo
            self.cti = cti
            self.doc_mode = doc_mode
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
            self.ttx_mode = ttx_mode
            self.auto_squeeze = auto_squeeze
            self.edge_mask = edge_mask
            self.auto_detect_standard = auto_detect_standard
            self.preferred_ntsc_core = preferred_ntsc_core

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
                                zoom_mode=self.zoom_mode, zoom_vstart=self.zoom_vstart, zoom_vstart_pal=self.zoom_vstart_pal,
                                direct480_scan=self.direct480_scan, direct480_hmode=self.direct480_hmode,
                                direct480_aspect=self.direct480_aspect,
                                pal_output=self.pal_output, pal_sd_hmode=self.pal_sd_hmode,
                                pal_sd_aspect=self.pal_sd_aspect,
                                cc_mode=self.cc_mode, ttx_mode=self.ttx_mode, auto_squeeze=self.auto_squeeze, edge_mask=self.edge_mask,
                                doc_mode=self.doc_mode, ire0_auto=self.ire0_auto,
                                active_analog_resampler=state.get("analog_resampler") if active and (source == "analog" or (source == "ac3" and self.ac3_output == "stereo")) else None,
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
            return dict(preference=self.preference, resampler=self.resampler, analog_resampler=self.analog_resampler, ac3_output=self.ac3_output, dts_output=self.dts_output, analog_cx=self.analog_cx, analog_channel=self.analog_channel, lip_sync_ms=self.lip_sync_ms, zoom_mode=self.zoom_mode, zoom_vstart=self.zoom_vstart, zoom_vstart_pal=self.zoom_vstart_pal, direct480_scan=self.direct480_scan, direct480_hmode=self.direct480_hmode, direct480_aspect=self.direct480_aspect, pal_output=self.pal_output, pal_sd_hmode=self.pal_sd_hmode, pal_sd_aspect=self.pal_sd_aspect, cc_mode=self.cc_mode, ttx_mode=self.ttx_mode, auto_squeeze=self.auto_squeeze, edge_mask=self.edge_mask, doc_mode=self.doc_mode, ire0_auto=self.ire0_auto, active_resampler=None, active_analog_resampler=None, selected=None, switching_available=False,
                        state="Hardware control not connected",
                        message="Preference saved for future audio switching. Current playback is unchanged.",
                        sources={s: dict(available=None, reason="Not monitored") for s in SOURCES})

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

DEFAULT_SYSFS_DIR = Path('/sys/class/misc/endgame-audio-return/device')


class Server(VideoHardwareMixin, ThreadingHTTPServer):
    daemon_threads = True
    tls_context = None
    tls_names = ()
    host_names = ()
    def __init__(self, address, settings, capture=None,
                 sysfs_dir=None,
                 video_rate_path=None,
                 rf_correction_path=None,
                 video_dnr_path=None,
                 video_cti_path=None,
                 video_rf_eq_path=None,
                 video_fm_wb_path=None,
                 video_phase2_path=None,
                 audio_mode_path=None,
                 vbi_path=None,
                 video_deint_path=None,
                 video_osd_path=None,
                 video_osd_cells_path=None,
                 video_cc_en_path=None,
                 video_cc_cells_path=None,
                 video_edge_mask_path=None,
                 video_cc_path=None,
                 video_wss_path=None,
                 video_health_path=None,
                 video_doc_path=None,
                 video_zoom_path=None,
                 video_snapshot_path=None,
                 core_firmware_dir=DEFAULT_FIRMWARE_DIR,
                 core_file=DEFAULT_CORE_FILE,
                 core_active_file=DEFAULT_ACTIVE_FILE,
                 core_switch_script=DEFAULT_SWITCH_SCRIPT,
                 switch_core_fn=None,
                 rf_probe_fn=None,
                 rf_diag_fn=None,
                 reboot_fn=None,
                 audio_ctrl_path=None,
                 audio_telemetry_path=None,
                 web_address_fn=None):
        base_sysfs = Path(sysfs_dir) if sysfs_dir is not None else DEFAULT_SYSFS_DIR
        self.cpu_meters = CpuMeters()
        self.settings = settings
        self.ethadc = None
        self.capture = capture
        self._bg_thread_lock = threading.Lock()
        self.video_rate_path = base_sysfs / 'video_rate' if video_rate_path is None else video_rate_path
        self.video_rate_lock = threading.Lock()
        self.rf_correction_path = base_sysfs / 'rf_correction' if rf_correction_path is None else rf_correction_path
        self.rf_correction_lock = threading.Lock()
        self.video_dnr_path = base_sysfs / 'video_dnr' if video_dnr_path is None else video_dnr_path
        self.video_dnr_lock = threading.Lock()
        self.video_cti_path = base_sysfs / 'video_cti' if video_cti_path is None else video_cti_path
        self.video_cti_lock = threading.Lock()
        self.video_rf_eq_path = base_sysfs / 'video_rf_eq' if video_rf_eq_path is None else video_rf_eq_path
        self.video_rf_eq_lock = threading.Lock()
        self.rf_eq_ctrl = RfEqAutoController()
        self._rf_eq_stop = threading.Event()
        self._rf_eq_thread = None
        self.video_fm_wb_path = base_sysfs / 'video_fm_wb' if video_fm_wb_path is None else video_fm_wb_path
        self.video_fm_wb_lock = threading.Lock()
        self.video_phase2_path = base_sysfs / 'video_phase2' if video_phase2_path is None else video_phase2_path
        self.video_phase2_lock = threading.Lock()
        self._p2_last_slope = 4
        self.audio_mode_path = base_sysfs / 'audio_mode' if audio_mode_path is None else audio_mode_path
        self.vbi_path = base_sysfs / 'vbi' if vbi_path is None else vbi_path
        self.video_deint_path = base_sysfs / 'video_deint' if video_deint_path is None else video_deint_path
        self.video_deint_lock = threading.Lock()
        self.video_osd_path = base_sysfs / 'video_osd' if video_osd_path is None else video_osd_path
        self.video_osd_cells_path = base_sysfs / 'video_osd_cells' if video_osd_cells_path is None else video_osd_cells_path
        self.video_cc_en_path = base_sysfs / 'video_cc_en' if video_cc_en_path is None else video_cc_en_path
        self.video_cc_cells_path = base_sysfs / 'video_cc_cells' if video_cc_cells_path is None else video_cc_cells_path
        self.video_edge_mask_path = base_sysfs / 'video_edge_mask' if video_edge_mask_path is None else video_edge_mask_path
        self.video_cc_path = base_sysfs / 'video_cc' if video_cc_path is None else video_cc_path
        self.video_wss_path = base_sysfs / 'video_wss' if video_wss_path is None else video_wss_path
        self.video_health_path = base_sysfs / 'video_health' if video_health_path is None else video_health_path
        self.video_doc_path = base_sysfs / 'video_doc' if video_doc_path is None else video_doc_path
        self.video_osd_lock = threading.Lock()
        self.video_cc_lock = threading.Lock()
        self.video_health_lock = threading.Lock()
        self.video_doc_lock = threading.Lock()
        self.auto_ire0_ctrl = AutoIre0Controller(confirm_polls=5, min_blocks_raw=4)
        self.disc_health = DiscHealthLogger(max_samples=7200)
        self._video_health_last = None
        self.video_zoom_path = base_sysfs / 'video_zoom' if video_zoom_path is None else video_zoom_path
        self.video_snapshot_path = base_sysfs / 'video_snapshot' if video_snapshot_path is None else video_snapshot_path
        self.core_firmware_dir = core_firmware_dir
        self.core_file = core_file
        self.core_active_file = core_active_file
        self.core_switch_script = core_switch_script
        self.switch_core_fn = switch_core_fn
        self.rf_probe_fn = rf_probe_fn
        self.rf_diag_fn = rf_diag_fn
        self.reboot_fn = reboot_fn
        self.core_lock = threading.Lock()
        self._rf_probe_lock = threading.Lock()
        self._core_switching_event = threading.Event()
        self._core_switch_state = {
            "switching": False,
            "target": None,
            "step": "",
            "error": "",
            "reboot_required": False,
        }
        self.auto_std_ctrl = AutoStandardController()
        self.video_zoom_lock = threading.Lock()
        self.cc_decoder = Cea608Decoder(channel=self.settings.cc_mode)
        self.ttx_decoder = TeletextDecoder(mode=self.settings.ttx_mode)
        self._cc_last_payload = None
        self._wss_squeeze_hits = 0
        self._wss_clear_hits = 0
        self._wss_auto_engaged = False
        self._wss_manual_override = False
        self._wss_saved_zoom_mode = None
        self._wss_last = None
        default_efm = (base_sysfs / 'efm') if sysfs_dir is not None else Path('/run/endgame-efm')
        self.audio_ctrl_path = default_efm / 'audio.ctrl' if audio_ctrl_path is None else audio_ctrl_path
        self.audio_ctrl_lock = threading.Lock()
        self.audio_telemetry_path = default_efm / 'audio.telemetry' if audio_telemetry_path is None else audio_telemetry_path
        self.web_address_fn = web_address_fn
        self._cached_web_addr = None
        self._cached_web_addr_ts = 0.0
        self._osd_last_web_addr = None
        self._osd_last_payload = None
        self._osd_notice_text = None
        self._osd_notice_until = 0.0
        self._osd_stop = threading.Event()
        self._osd_thread = None
        self.token = secrets.token_urlsafe(32)
        super().__init__(address, Handler)
        self.restore_video_dnr()
        self.restore_video_cti()
        self.restore_video_doc()
        self.restore_video_fm_wb()
        self.restore_video_rf_eq()
        self.restore_video_phase2()
        self.restore_video_zoom()
        self.restore_video_osd()
        self.restore_video_cc()
        self.restore_video_edge_mask()
        self.restore_video_wss()
        self.restore_video_health()
        self.write_audio_ctrl()
        cinfo = self.fpga_core_info()
        if cinfo.get("dual_standard_installed") and cinfo.get("live_switch_supported") and self.settings.auto_detect_standard:
            self.ensure_osd_thread()


    def server_close(self):
        self._osd_stop.set()
        self._rf_eq_stop.set()
        if self._osd_thread is not None and self._osd_thread.is_alive():
            self._osd_thread.join(timeout=1.0)
        if self._rf_eq_thread is not None and self._rf_eq_thread.is_alive():
            self._rf_eq_thread.join(timeout=1.0)
        super().server_close()

    def fpga_core_info(self):
        info = core_status(
            self.core_firmware_dir,
            self.core_file,
            self.core_active_file,
            self.core_switch_script,
        )
        if self.switch_core_fn is not None:
            info["live_switch_supported"] = True
        with self.core_lock:
            sw = dict(self._core_switch_state)
        obs = self.auto_std_ctrl.last_observation
        info.update({
            "switching": sw["switching"],
            "switching_target": sw["target"],
            "switching_step": sw["step"],
            "switch_error": sw["error"],
            "reboot_required": sw["reboot_required"] or (info["pending_reboot"] and not info["live_switch_supported"]),
            "auto_detect_standard": self.settings.auto_detect_standard,
            "preferred_ntsc_core": self.settings.preferred_ntsc_core,
            "last_detected_standard": self.auto_std_ctrl.last_detected_standard,
            "last_auto_message": self.auto_std_ctrl.last_switch_message,
            "last_probe": {
                "standard": obs["standard"],
                "confidence": obs["confidence"],
                "f_p5_mhz": obs["f_p5_mhz"],
                "band_ratio_db": obs["band_ratio_db"],
            } if obs else None,
        })
        return info

    def _capture_busy(self):
        if self.capture is not None:
            cap_phase = self.capture.status().get("phase")
            if cap_phase not in (None, "idle", "ready", "unavailable"):
                return True
        return False

    def _stream_replay_busy(self):
        rt = self.settings.status()
        if rt.get("rf_source") == "stream":
            return True
        if rt.get("selected") is not None and rt.get("rf_source") != "adc":
            return True
        try:
            if int(Path("/sys/module/endgame_rf_dma/refcnt").read_text().strip()) > 0:
                return True
        except (OSError, ValueError):
            pass
        return False

    def start_live_core_switch(self, target_core: str, *, manual: bool = True, sync: bool = False):
        """Start (or run synchronously) a ~3 s zero-reboot live FPGA core switch."""
        if self._capture_busy():
            raise LiveSwitchError("Wait for active RF capture to finish before switching FPGA core.", busy=True)
        # Validate core & SHA-256 up front without mutating core_file before live switch succeeds
        validate_core_target(target_core, firmware_dir=self.core_firmware_dir, verify_sha=True)
        if self.switch_core_fn is None:
            info_pre = core_status(self.core_firmware_dir, self.core_file, self.core_active_file, self.core_switch_script)
            if not info_pre["live_switch_supported"]:
                write_selected_core(target_core, firmware_dir=self.core_firmware_dir, core_file=self.core_file, verify_sha=False)
                raise LiveSwitchError("Live switching is not installed on this device; cold reboot required.", reboot_required=True)
        if manual and is_ntsc_core(target_core) and target_core in ("ntsc", "direct480"):
            try:
                self.settings.save(preferred_ntsc_core=target_core)
            except OSError:
                pass

        with self.core_lock:
            if self._core_switch_state["switching"]:
                raise LiveSwitchError("An FPGA core switch is already in progress.", busy=True)
            self._core_switching_event.set()
            self._core_switch_state.update(
                switching=True,
                target=target_core,
                step="Preparing live FPGA core switch…",
                error="",
                reboot_required=False,
            )

        def _on_step(msg: str):
            with self.core_lock:
                self._core_switch_state["step"] = msg

        def _run():
            err_msg = ""
            reboot_req = False
            try:
                # Wait for any in-flight sysfs poll or /dev/endgame-rf-capture auto-probe to close cleanly
                time.sleep(0.15)
                with self._rf_probe_lock:
                    pass
                if self.switch_core_fn is not None:
                    self.switch_core_fn(target_core, on_step=_on_step)
                else:
                    switch_core_live(
                        target_core,
                        firmware_dir=self.core_firmware_dir,
                        core_file=self.core_file,
                        active_file=self.core_active_file,
                        switch_script=self.core_switch_script,
                        verify_sha=False,  # already verified above
                        on_step=_on_step,
                    )
                _on_step("Restoring picture & audio settings…")
                if not manual:
                    lbl = {"ntsc": "NTSC 720p", "direct480": "NTSC 480p/i", "pal": "PAL 720p/576p"}.get(
                        target_core, target_core.upper()
                    )
                    self._osd_notice_text = f"AUTO-SWITCH -> {lbl}"
                    self._osd_notice_until = time.monotonic() + 5.0
                self.restore_all_video_after_core_switch()
                self.auto_std_ctrl.reset_for_switch(
                    manual=manual,
                    message=("" if manual else self.auto_std_ctrl.last_switch_message),
                )
            except LiveSwitchError as exc:
                err_msg = str(exc)
                reboot_req = exc.reboot_required
                if reboot_req:
                    try:
                        write_selected_core(target_core, firmware_dir=self.core_firmware_dir, core_file=self.core_file, verify_sha=False)
                    except (OSError, ValueError):
                        pass
            except Exception as exc:
                err_msg = str(exc) or "Live FPGA core switch failed."
                reboot_req = True
                try:
                    write_selected_core(target_core, firmware_dir=self.core_firmware_dir, core_file=self.core_file, verify_sha=False)
                except (OSError, ValueError):
                    pass
            finally:
                with self.core_lock:
                    self._core_switch_state.update(
                        switching=False,
                        target=None,
                        step="",
                        error=err_msg,
                        reboot_required=reboot_req,
                    )
                    self._core_switching_event.clear()

        if sync:
            _run()
            info = self.fpga_core_info()
            if info["switch_error"]:
                raise LiveSwitchError(info["switch_error"], reboot_required=info["reboot_required"])
            return info

        threading.Thread(target=_run, name="endgame-core-switch", daemon=True).start()
        return self.fpga_core_info()

    def poll_auto_standard(self):
        """Non-intrusive background check for NTSC/PAL mismatch on live ADC input."""
        if not self.settings.auto_detect_standard:
            return None
        if self._core_switching_event.is_set() or self._capture_busy():
            return None
        if self.ethadc is not None and ethadc_enabled(self.ethadc.path):
            return None
        cinfo = core_status(self.core_firmware_dir, self.core_file, self.core_active_file, self.core_switch_script)
        live_ok = cinfo["live_switch_supported"] or (self.switch_core_fn is not None)
        if not (cinfo["dual_standard_installed"] and live_ok):
            return None
        if self._stream_replay_busy():
            return None

        video_active = self._video_signal_active()
        if not self.auto_std_ctrl.should_probe(enabled=True, video_active=video_active):
            return None

        probe_fn = self.rf_probe_fn or probe_live_rf_standard
        try:
            with self._rf_probe_lock:
                if self._core_switching_event.is_set():
                    return None
                obs = probe_fn()
        except Exception:
            return None
        target = self.auto_std_ctrl.observe(
            obs,
            active_is_pal=bool(cinfo["is_pal"]),
            preferred_ntsc_core=self.settings.preferred_ntsc_core,
            video_active=video_active,
        )
        if target and target != cinfo["active"]:
            try:
                self.start_live_core_switch(target, manual=False, sync=False)
                return target
            except (LiveSwitchError, ValueError, OSError):
                return None
        return None

    def rf_diagnostics_snapshot(self, *, std_hint: str | None = None):
        """Capture a single non-intrusive RF Spectrum + Waveform + Vectorscope snapshot."""
        if self._core_switching_event.is_set():
            return 409, {"error": "FPGA core switch is in progress.", "busy": True}
        if self._capture_busy():
            return 409, {"error": "RF recording is active; live scopes paused.", "busy": True}
        if self.ethadc is not None and ethadc_enabled(self.ethadc.path):
            return 409, {"error": "ETHADC live RF stream is active; live scopes paused.", "busy": True}
        if self._stream_replay_busy():
            return 409, {"error": "Ethernet RF replay stream is active; live scopes paused.", "busy": True}
        hint = std_hint or ("pal" if self.is_pal_active() else "ntsc")
        diag_fn = self.rf_diag_fn or (lambda h: capture_live_rf_diagnostics(std_hint=h))
        with self._rf_probe_lock:
            if self._core_switching_event.is_set():
                return 409, {"error": "FPGA core switch is in progress.", "busy": True}
            try:
                res = diag_fn(hint)
            except Exception:
                res = None
        if res is None:
            return 503, {"error": "RF diagnostics unavailable (device busy or native library missing).", "busy": False}
        return 200, res

    def schedule_reboot(self):
        if self.reboot_fn is not None:
            self.reboot_fn()
            return
        def _do_reboot():
            time.sleep(0.6)
            subprocess.run(["systemctl", "reboot"], check=False)
        threading.Thread(target=_do_reboot, name="endgame-reboot", daemon=True).start()

    def handle_error(self, request, client_address):
        import sys
        exc = sys.exc_info()[1]
        if isinstance(exc, (ssl.SSLError, OSError, TimeoutError)):
            return
        super().handle_error(request, client_address)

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
        allowed.update(self.server.host_names)
        if isinstance(self.connection, ssl.SSLSocket):
            allowed.update(self.server.tls_names)
        if "127.0.0.1" in allowed:
            allowed.add("localhost")
        return host.lower() in allowed

    def do_GET(self):
        if not self.valid_host():
            return self.reply(403, {"error": "Use the device address"})
        if self.path == "/":
            return self.reply(200, PAGE, "text/html")
        if self.path == "/app.js":
            return self.reply(200, JS, "text/javascript")
        if self.path == "/api/status":
            return self.reply(200, dict(
                self.server.settings.status(),
                token=self.server.token,
                cpu_percent=self.server.cpu_meters.sample(),
                ethadc_cubic=bool(self.server.ethadc and ethadc_enabled(self.server.ethadc.path)),
                fpga_core=self.server.fpga_core_info(),
                **self.server.video_status_snapshot(),
            ))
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
        if self.path == '/api/rf-diag' or self.path.startswith('/api/rf-diag?'):
            code, payload = self.server.rf_diagnostics_snapshot()
            return self.reply(code, payload)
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
        if self.path not in ("/api/preference", "/api/resampler", "/api/ac3-output", "/api/dts-output", "/api/analog-cx", "/api/analog-channel", "/api/lip-sync", '/api/rf/capture', '/api/rf/discard', '/api/video-rate', '/api/video-zoom', '/api/direct480', '/api/pal-output', '/api/fpga-core', '/api/fpga-auto-standard', '/api/reboot', '/api/video-edge-mask', '/api/video-auto-squeeze', '/api/video-ire0-auto', '/api/disc-health/reset', '/api/rf-correction', '/api/video-dnr', '/api/video-cti', '/api/video-doc', '/api/video-rf-eq', '/api/video-fm-wb', '/api/video-phase2', '/api/video-preset', '/api/video-deint/reset', '/api/video-osd', '/api/video-cc', '/api/ethadc'):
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
                is_pal = self.server.is_pal_active()
                allowed_modes = TTX_MODES if is_pal else CC_MODES
                if not isinstance(data, dict) or set(data) != {'mode'} or data['mode'] not in allowed_modes:
                    err_msg = (
                        'Expected Teletext mode off, auto, 888, 889, 777, 150, 199, or 699'
                        if is_pal else 'Expected mode off, cc1, cc2, cc3, or cc4'
                    )
                    return self.reply(400, {'error': err_msg})
                mode = data['mode']
                want = 1 if mode != 'off' else 0
                with self.server.video_cc_lock:
                    if self.server.switch_state(self.server.video_cc_en_path) is None:
                        return self.reply(409, {'error': 'Subtitles/captions are unavailable'})
                    if is_pal:
                        self.server.ttx_decoder.set_mode(mode)
                    else:
                        self.server.cc_decoder.set_channel(mode)
                    self.server.push_cc_cells(force=True)
                    if want:
                        self.server.ensure_osd_thread()
                    try:
                        self.server.video_cc_en_path.write_text(f"{want}\n")
                    except OSError:
                        return self.reply(503, {'error': 'Subtitles/captions write failed'})
                    en = self.server.switch_state(self.server.video_cc_en_path)
                    if en is None or en['requested'] != want:
                        return self.reply(503, {'error': 'Subtitles/captions readback failed'})
                    try:
                        if is_pal:
                            self.server.settings.save(ttx_mode=mode)
                        else:
                            self.server.settings.save(cc_mode=mode)
                    except OSError:
                        return self.reply(503, {'error': 'Could not persist subtitles/captions setting'})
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
                    self.server._wss_squeeze_hits = 0
                    self.server._wss_clear_hits = 0
                    if not want and self.server._wss_auto_engaged:
                        restore_mode = self.server.default_aspect_mode() if self.server._wss_saved_zoom_mode is None else self.server._wss_saved_zoom_mode
                        cur = self.server.zoom_state(self.server.video_zoom_path)
                        if cur is not None:
                            try:
                                self.server.video_zoom_path.write_text(f"{restore_mode} {cur['vstart_requested']}\n")
                            except OSError:
                                pass
                        self.server._wss_auto_engaged = False
                        self.server._wss_saved_zoom_mode = None
                if want:
                    self.server.ensure_osd_thread()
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
            if self.path == '/api/video-doc':
                if (not isinstance(data, dict) or set(data) != {'doc_mode'} or
                        type(data['doc_mode']) is not int or data['doc_mode'] not in DOC_MODES):
                    return self.reply(400, {'error': 'Expected doc_mode 0..2'})
                doc_m = data['doc_mode']
                path = self.server.video_doc_path
                with self.server.video_doc_lock:
                    if self.server.doc_state(path) is None:
                        return self.reply(409, {'error': 'Dropout concealment control is unavailable'})
                    try:
                        path.write_text(f"{doc_m}\n")
                    except OSError:
                        return self.reply(503, {'error': 'Dropout concealment write failed'})
                    state = self.server.doc_state(path)
                    if state is None or state['requested'] != doc_m:
                        return self.reply(503, {'error': 'Dropout concealment readback failed'})
                    try:
                        self.server.settings.save(doc_mode=doc_m)
                    except OSError:
                        return self.reply(503, {'error': 'Could not persist dropout concealment setting'})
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
                    self.server.rf_eq_ctrl.reset()
                    if want_mode == 'off':
                        try:
                            path.write_text('0\n')
                        except OSError:
                            return self.reply(503, {'error': 'RF dispersion EQ write failed'})
                        try:
                            self.server.settings.save(rf_eq=want_mode)
                        except OSError:
                            return self.reply(503, {'error': 'Could not persist RF dispersion EQ setting'})
                    else:
                        try:
                            self.server.settings.save(rf_eq=want_mode)
                        except OSError:
                            return self.reply(503, {'error': 'Could not persist RF dispersion EQ setting'})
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
                    hw_rfsic = 0 if self.server.is_pal_active() else rfsic
                    try:
                        path.write_text(f"{hw_rfsic} {yc_align} {asym_iq} {cfl} {b5_wiener} {slope}\n")
                    except OSError:
                        return self.reply(503, {'error': 'Phase 2 PQ write failed'})
                    state = self.server.phase2_state(path)
                    if (state is None or state['rfsic'] != hw_rfsic or state['yc_align'] != yc_align or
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
                doc_st = None
                with self.server.video_doc_lock:
                    if self.server.doc_state(self.server.video_doc_path) is not None:
                        try:
                            self.server.video_doc_path.write_text(f"{p['doc_mode']}\n")
                        except OSError:
                            return self.reply(503, {'error': 'Preset DOC write failed'})
                        doc_st = self.server.doc_state(self.server.video_doc_path)
                        if doc_st is None or doc_st['requested'] != p['doc_mode']:
                            return self.reply(503, {'error': 'Preset DOC readback failed'})
                        save_kwargs['doc_mode'] = p['doc_mode']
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
                        hw_rfsic = 0 if self.server.is_pal_active() else p['rfsic']
                        try:
                            self.server.video_phase2_path.write_text(
                                f"{hw_rfsic} {p['yc_align']} {p['asym_iq']} {p['cfl']} {p['b5_wiener']} {slope}\n"
                            )
                        except OSError:
                            return self.reply(503, {'error': 'Preset Advanced PQ write failed'})
                        p2_st = self.server.phase2_state(self.server.video_phase2_path)
                        if (p2_st is None or p2_st['rfsic'] != hw_rfsic or
                                p2_st['yc_align'] != p['yc_align'] or p2_st['asym_iq'] != p['asym_iq'] or
                                p2_st['cfl'] != p['cfl'] or p2_st['b5_wiener'] != p['b5_wiener']):
                            return self.reply(503, {'error': 'Preset Advanced PQ readback failed'})
                        self.server._p2_last_slope = slope
                        save_kwargs.update(rfsic=p['rfsic'], yc_align=p['yc_align'],
                                           asym_iq=p['asym_iq'], cfl=p['cfl'], b5_wiener=p['b5_wiener'])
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
                            prev_rf_eq = self.server.settings.rf_eq
                            self.server.settings.rf_eq = p['rf_eq']
                            try:
                                self.server._rf_eq_step_locked()
                            finally:
                                self.server.settings.rf_eq = prev_rf_eq
                            self.server.ensure_rf_eq_thread()
                try:
                    self.server.settings.save(**save_kwargs)
                except OSError:
                    return self.reply(503, {'error': 'Could not persist picture preset'})
                if rf_eq_avail:
                    rf_eq_st = self.server.video_rf_eq()
                if p2_st is not None and p['b5_wiener'] == 1:
                    self.server.ensure_rf_eq_thread()
                return self.reply(200, dict(
                    preset=name,
                    video_dnr=dnr_st,
                    video_cti=cti_st,
                    video_doc=doc_st,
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
                is_pal = self.server.is_pal_active()
                vmin, vmax, _, _ = self.server.zoom_vstart_bounds()
                if (not isinstance(data, dict) or not data or not set(data).issubset(allowed) or
                        ('mode' in data and (type(data['mode']) is not int or data['mode'] not in ZOOM_MODES)) or
                        ('vstart' in data and (type(data['vstart']) is not int or not (vmin <= data['vstart'] <= vmax)))):
                    return self.reply(400, {'error': f'Expected mode (0..2) and/or vstart ({vmin}..{vmax})'})
                path = self.server.video_zoom_path
                with self.server.video_zoom_lock:
                    cur = self.server.zoom_state(path)
                    if cur is None:
                        return self.reply(409, {'error': 'Display zoom control is unavailable'})
                    mode = data.get('mode', cur['mode_requested'])
                    if 'vstart' in data:
                        vstart = data['vstart']
                    elif is_pal and cur['vstart_requested'] >= PAL_SD_VSTART_BASE:
                        vstart = self.server.settings.zoom_vstart_pal
                    else:
                        vstart = cur['vstart_requested']
                    try:
                        path.write_text(f"{mode} {vstart}\n")
                    except OSError:
                        return self.reply(503, {'error': 'Display zoom write failed'})
                    state = self.server.zoom_state(path)
                    if state is None or state['mode_requested'] != mode or state['vstart_requested'] != vstart:
                        return self.reply(503, {'error': 'Display zoom readback failed'})
                    try:
                        vkw = {'zoom_vstart_pal': vstart, 'pal_output': '720p'} if is_pal else {'zoom_vstart': vstart}
                        if 'mode' in data:
                            self.server.settings.save(zoom_mode=mode, **vkw)
                        else:
                            self.server.settings.save(**vkw)
                    except OSError:
                        return self.reply(503, {'error': 'Could not persist display zoom setting'})
                    if 'mode' in data:
                        self.server._wss_auto_engaged = False
                        self.server._wss_saved_zoom_mode = None
                        self.server._wss_squeeze_hits = 0
                        wss_sq = bool(self.server._wss_last and self.server._wss_last.get('valid') and self.server._wss_last.get('is_squeeze'))
                        self.server._wss_manual_override = bool(wss_sq and mode != 2)
                return self.reply(200, self.server._annotate_zoom_for_core(state))
            if self.path == '/api/direct480':
                allowed = {'scan', 'hmode', 'aspect'}
                if (not isinstance(data, dict) or not data or not set(data).issubset(allowed) or
                        ('scan' in data and (type(data['scan']) is not int or data['scan'] not in DIRECT480_SCAN_MODES)) or
                        ('hmode' in data and (type(data['hmode']) is not int or data['hmode'] not in DIRECT480_HMODES)) or
                        ('aspect' in data and (type(data['aspect']) is not int or data['aspect'] not in DIRECT480_ASPECT_MODES))):
                    return self.reply(400, {'error': 'Expected scan (0..1), hmode (0..1), and/or aspect (0 or 2)'})
                if not self.server.is_direct480_active():
                    return self.reply(409, {'error': 'Direct 480p/480i FPGA core is not active'})
                path = self.server.video_zoom_path
                with self.server.video_zoom_lock:
                    cur = self.server.zoom_state(path)
                    if cur is None:
                        return self.reply(409, {'error': 'Direct 480 display control is unavailable'})
                    scan = data.get('scan', self.server.settings.direct480_scan)
                    hmode = data.get('hmode', self.server.settings.direct480_hmode)
                    aspect = data.get('aspect', self.server.settings.direct480_aspect)
                    hw_mode = 2 if (self.server._wss_auto_engaged and 'aspect' not in data) else aspect
                    hw_vstart = (hmode << 1) | scan
                    try:
                        path.write_text(f"{hw_mode} {hw_vstart}\n")
                    except OSError:
                        return self.reply(503, {'error': 'Direct 480 display write failed'})
                    state = self.server.zoom_state(path)
                    if state is None or state['mode_requested'] != hw_mode or state['vstart_requested'] != hw_vstart:
                        return self.reply(503, {'error': 'Direct 480 display readback failed'})
                    try:
                        self.server.settings.save(
                            direct480_scan=scan,
                            direct480_hmode=hmode,
                            direct480_aspect=aspect,
                        )
                    except OSError:
                        return self.reply(503, {'error': 'Could not persist Direct 480 settings'})
                    if 'aspect' in data:
                        self.server._wss_auto_engaged = False
                        self.server._wss_saved_zoom_mode = None
                        self.server._wss_squeeze_hits = 0
                        wss_sq = bool(self.server._wss_last and self.server._wss_last.get('valid') and self.server._wss_last.get('is_squeeze'))
                        self.server._wss_manual_override = bool(wss_sq and aspect != 2)
                return self.reply(200, dict(state, scan=scan, hmode=hmode, aspect=aspect))
            if self.path == '/api/pal-output':
                allowed = {'output', 'hmode', 'aspect'}
                if (not isinstance(data, dict) or not data or not set(data).issubset(allowed) or
                        ('output' in data and data['output'] not in PAL_OUTPUT_MODES) or
                        ('hmode' in data and (type(data['hmode']) is not int or data['hmode'] not in DIRECT480_HMODES)) or
                        ('aspect' in data and (type(data['aspect']) is not int or data['aspect'] not in DIRECT480_ASPECT_MODES))):
                    return self.reply(400, {'error': 'Expected output (720p|576p|576i), hmode (0..1), and/or aspect (0 or 2)'})
                if not self.server.is_pal_active():
                    return self.reply(409, {'error': 'PAL FPGA core is not active'})
                path = self.server.video_zoom_path
                with self.server.video_zoom_lock:
                    cur = self.server.zoom_state(path)
                    if cur is None:
                        return self.reply(409, {'error': 'PAL output control is unavailable'})
                    output = data.get('output', self.server.settings.pal_output)
                    hmode = data.get('hmode', self.server.settings.pal_sd_hmode)
                    aspect = data.get('aspect', self.server.settings.pal_sd_aspect)
                    if output == '720p':
                        hw_mode = 2 if (self.server._wss_auto_engaged and 'aspect' not in data) else self.server.settings.zoom_mode
                        hw_vstart = self.server.settings.zoom_vstart_pal
                    else:
                        hw_mode = 2 if (self.server._wss_auto_engaged and 'aspect' not in data) else aspect
                        hw_vstart = PAL_SD_VSTART_BASE | (hmode << 1) | (1 if output == '576i' else 0)
                    try:
                        path.write_text(f"{hw_mode} {hw_vstart}\n")
                    except OSError:
                        return self.reply(503, {'error': 'PAL output write failed'})
                    state = self.server.zoom_state(path)
                    if state is None or state['mode_requested'] != hw_mode or state['vstart_requested'] != hw_vstart:
                        return self.reply(503, {'error': 'PAL output readback failed'})
                    try:
                        self.server.settings.save(
                            pal_output=output,
                            pal_sd_hmode=hmode,
                            pal_sd_aspect=aspect,
                        )
                    except OSError:
                        return self.reply(503, {'error': 'Could not persist PAL output settings'})
                    if 'aspect' in data:
                        self.server._wss_auto_engaged = False
                        self.server._wss_saved_zoom_mode = None
                        self.server._wss_squeeze_hits = 0
                        wss_sq = bool(self.server._wss_last and self.server._wss_last.get('valid') and self.server._wss_last.get('is_squeeze'))
                        self.server._wss_manual_override = bool(wss_sq and aspect != 2)
                return self.reply(200, self.server._annotate_zoom_for_core(state))
            if self.path == '/api/fpga-core':
                if (not isinstance(data, dict) or not (set(data) <= {'core', 'apply', 'sync'}) or
                        'core' not in data or not isinstance(data['core'], str)):
                    return self.reply(400, {'error': 'Expected FPGA core name'})
                apply_mode = data.get('apply', 'reboot')
                if apply_mode not in ('reboot', 'live'):
                    return self.reply(400, {'error': 'Expected apply mode live or reboot'})
                sync_mode = bool(data.get('sync', False))
                target_core = data['core'].strip()
                if apply_mode == 'live':
                    try:
                        cinfo = self.server.start_live_core_switch(target_core, manual=True, sync=sync_mode)
                    except LiveSwitchError as exc:
                        return self.reply(409, {'error': str(exc), 'busy': exc.busy, 'reboot_required': exc.reboot_required})
                    except FileNotFoundError as exc:
                        return self.reply(409, {'error': str(exc)})
                    except ValueError as exc:
                        return self.reply(400, {'error': str(exc)})
                    except OSError:
                        return self.reply(503, {'error': 'Could not switch FPGA core'})
                    return self.reply(200, cinfo)
                with self.server.core_lock:
                    try:
                        write_selected_core(
                            target_core,
                            firmware_dir=self.server.core_firmware_dir,
                            core_file=self.server.core_file,
                            verify_sha=True,
                        )
                    except FileNotFoundError as exc:
                        return self.reply(409, {'error': str(exc)})
                    except ValueError as exc:
                        return self.reply(400, {'error': str(exc)})
                    except OSError:
                        return self.reply(503, {'error': 'Could not persist selected FPGA core'})
                if is_ntsc_core(target_core) and target_core in ('ntsc', 'direct480'):
                    try:
                        self.server.settings.save(preferred_ntsc_core=target_core)
                    except OSError:
                        pass
                return self.reply(200, self.server.fpga_core_info())
            if self.path == '/api/fpga-auto-standard':
                if not isinstance(data, dict) or set(data) != {'auto_detect_standard'} or type(data['auto_detect_standard']) is not bool:
                    return self.reply(400, {'error': 'Expected boolean auto_detect_standard'})
                try:
                    self.server.settings.save(auto_detect_standard=data['auto_detect_standard'])
                except OSError:
                    return self.reply(503, {'error': 'Could not persist auto-detect setting'})
                if data['auto_detect_standard']:
                    self.server.auto_std_ctrl.reset_for_switch(manual=False)
                    self.server.auto_std_ctrl._cooldown_until = 0.0
                    self.server.ensure_osd_thread()
                return self.reply(200, self.server.fpga_core_info())
            if self.path == '/api/reboot':
                if not isinstance(data, dict) or data:
                    return self.reply(400, {'error': 'Expected empty JSON object'})
                if self.server.capture is not None:
                    cap_phase = self.server.capture.status().get('phase')
                    if cap_phase not in (None, 'idle', 'ready', 'unavailable'):
                        return self.reply(409, {'error': 'Wait for active RF capture to finish before rebooting'})
                cinfo = self.server.fpga_core_info()
                self.reply(200, {'ok': True, 'rebooting': True, 'selected': cinfo['selected'], 'selected_label': cinfo['selected_label']})
                self.server.schedule_reboot()
                return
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
    parser.add_argument("--host-name", action="append", default=[], help="Additional dashboard hostname accepted over HTTP/HTTPS")
    parser.add_argument("--ethadc-settings", type=Path, help="Persistent ETHADC service configuration")
    args = parser.parse_args()
    if bool(args.tls_cert) != bool(args.tls_key) or (args.tls_name and not args.tls_cert):
        parser.error("HTTPS requires both --tls-cert and --tls-key")
    capture = None
    if args.rf_capture_dir:
        from hps.rf_snapshot import Capture
        capture = Capture(args.rf_capture_dir, args.rf_capture_client)
    with Server((args.bind, args.port), Settings(args.settings, args.runtime), capture) as server:
        server.host_names = {name.lower() for name in args.host_name}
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
