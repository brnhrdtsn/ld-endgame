"""Video/OSD/CC/WSS/RF-EQ hardware polling loops and sysfs snapshot parsers.

Split out of hps.audio_web to keep HTTP routing separate from FPGA hardware
control loops. Prefers the single-lock `video_snapshot` sysfs attribute exposed
by endgame_audio_return.ko (1 syscall / 1 mutex hold instead of 14+), with
automatic transparent fallback to individual sysfs files on older driver builds
or unit-test mocks.
"""
import json
import os
import socket
import subprocess
import threading
import time
from hps.cea608_decoder import parse_video_cc_sysfs
from hps.disc_health import parse_video_doc_sysfs, parse_video_health_sysfs
from hps.fpga_core import is_pal_core
from hps.osd_renderer import render_osd_payload
from hps.rf_eq_solver import parse_video_rf_eq_sysfs, rho_db_to_b5_slope
from hps.vbi_decoder import decode_vbi_frame, decode_wss_word, parse_vbi_sysfs, parse_wss_sysfs

ZOOM_MODES = (0, 1, 2)
ZOOM_VSTART_MIN = 0
ZOOM_VSTART_MAX = 120
ZOOM_VSTART_DEFAULT = 60
PAL_ZOOM_VSTART_MAX = 72
PAL_ZOOM_VSTART_DEFAULT = 36
PAL_OUTPUT_MODES = ("720p", "576p", "576i")
PAL_SD_VSTART_BASE = 96
DIRECT480_SCAN_MODES = (0, 1)
DIRECT480_HMODES = (0, 1)
DIRECT480_ASPECT_MODES = (0, 2)
EDGE_MASK_MODES = (0, 1, 2, 3)
DNR_MODES = (0, 1, 2, 3)
DOC_MODES = (0, 1, 2)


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


def parse_video_snapshot(text):
    """Parse key=value lines emitted by endgame_audio_return's video_snapshot sysfs file."""
    out = {}
    for line in text.splitlines():
        if "=" not in line:
            continue
        k, v = line.split("=", 1)
        k = k.strip()
        if k:
            out[k] = v.strip()
    return out


def parse_switch_text(text):
    try:
        requested, applied = map(int, text.split())
        if requested in (0, 1) and applied in (0, 1):
            return dict(requested=requested, applied=applied)
    except (AttributeError, ValueError):
        pass
    return None


def parse_edge_mask_text(text):
    try:
        parts = list(map(int, text.split()))
        if len(parts) == 2 and all(v in EDGE_MASK_MODES for v in parts):
            return dict(requested=parts[0], applied=parts[1])
    except (AttributeError, ValueError):
        pass
    return None


def parse_deint_text(text):
    try:
        parts = list(map(int, text.split()))
        if (len(parts) == 5 and all(v in (0, 1) for v in parts[:4]) and
                0 <= parts[4] <= 65535):
            active, mode_ivtc, locked, film_req, fallbacks = parts
            mode = ("ivtc" if mode_ivtc else "bwdif") if active else "idle"
            return dict(active=bool(active), mode=mode,
                        cadence_locked=bool(locked), film_request=bool(film_req),
                        bwdif_fallbacks=fallbacks)
    except (AttributeError, ValueError):
        pass
    return None


def parse_audio_mode_text(text):
    try:
        parts = list(map(int, text.split()))
        if len(parts) == 3 and parts[0] in (0, 1, 2, 3) and parts[1] in (0, 1, 2, 3) and parts[2] in (0, 1):
            return dict(requested=parts[0], applied=parts[1], busy=bool(parts[2]))
    except (AttributeError, ValueError):
        pass
    return None


def parse_dnr_text(text):
    try:
        parts = list(map(int, text.split()))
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
    except (AttributeError, ValueError):
        pass
    return None


def parse_phase2_text(text):
    try:
        parts = list(map(int, text.split()))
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
    except (AttributeError, ValueError):
        pass
    return None


def parse_zoom_text(text):
    try:
        parts = list(map(int, text.split()))
        if (len(parts) == 4 and parts[0] in ZOOM_MODES and parts[2] in ZOOM_MODES and
                ZOOM_VSTART_MIN <= parts[1] <= ZOOM_VSTART_MAX and
                ZOOM_VSTART_MIN <= parts[3] <= ZOOM_VSTART_MAX):
            return dict(mode_requested=parts[0], vstart_requested=parts[1],
                        mode_applied=parts[2], vstart_applied=parts[3])
    except (AttributeError, ValueError):
        pass
    return None


def parse_cti_text(text):
    try:
        parts = list(map(int, text.split()))
        if len(parts) == 2 and all(v in DNR_MODES for v in parts):
            return dict(requested=parts[0], applied=parts[1])
    except (AttributeError, ValueError):
        pass
    return None


def parse_doc_text(text):
    return parse_video_doc_sysfs(text) if text is not None else None


class VideoHardwareMixin:
    """Hardware restore, background polling, and batched telemetry methods for Server."""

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

    def read_video_snapshot(self):
        """Read batched non-destructive video CSR snapshot in 1 syscall, or None if unavailable."""
        path = getattr(self, "video_snapshot_path", None)
        if path is None:
            return None
        try:
            text = path.read_text()
        except OSError:
            return None
        snap = parse_video_snapshot(text)
        return snap if snap else None

    def _format_rf_eq_tel(self, tel, *, video_active=True):
        return dict(
            mode=self.settings.rf_eq,
            requested=tel.req,
            applied=tel.applied,
            locked=bool(self.rf_eq_ctrl.locked and video_active),
            seq=tel.seq,
            valid=bool(tel.valid and video_active),
            rho_db=round(tel.rho_db, 2),
            dphi_deg=round(tel.dphi_deg, 2),
            coherence=round(tel.coherence, 3),
        )

    def _active_subtitle_mode(self):
        return self.settings.ttx_mode if self.is_pal_active() else self.settings.cc_mode

    def _format_video_cc_from_en(self, en):
        if en is None:
            return None
        if self.is_pal_active():
            return dict(
                standard="teletext",
                mode=self.settings.ttx_mode,
                enabled_requested=bool(en["requested"]),
                enabled_applied=bool(en["applied"]),
                present=bool(self.ttx_decoder.present),
                active_page=self.ttx_decoder.active_page,
                subtitle_pages=sorted(self.ttx_decoder.subtitle_pages),
                packets_decoded=self.ttx_decoder.packets_decoded,
                lines=self.ttx_decoder.displayed_lines(),
            )
        return dict(
            standard="cea608",
            mode=self.settings.cc_mode,
            enabled_requested=bool(en["requested"]),
            enabled_applied=bool(en["applied"]),
            present=bool(self.cc_decoder.present),
            lines=self.cc_decoder.displayed_lines(),
        )

    def _format_video_wss(self, wss, *, video_active=True, pal=False):
        if wss is None:
            return None
        if not video_active:
            wss = decode_wss_word(0, valid=False, seq=wss.get("seq", 0), pal=pal)
        wss["auto_squeeze"] = bool(self.settings.auto_squeeze)
        wss["auto_engaged"] = bool(self._wss_auto_engaged)
        return wss

    def _format_video_health(self, health, *, video_active=True):
        if health is None:
            return None
        if not video_active:
            health = dict(health, ped_valid=False)
        with self.video_health_lock:
            self._video_health_last = health
            auto_st = self.auto_ire0_ctrl.status(self.settings.ire0, health)
        health["ire0_auto"] = bool(self.settings.ire0_auto)
        health["auto_ire0"] = auto_st
        return health

    @staticmethod
    def _mask_vbi_if_idle(vbi, video_active):
        if vbi is None or video_active:
            return vbi
        return decode_vbi_frame([0, 0, 0, 0, 0, 0], 0, vbi.get("seq", 0))

    def is_direct480_active(self):
        return self.fpga_core_info().get("active") == "direct480"

    def is_pal_active(self):
        return is_pal_core(self.fpga_core_info().get("active", ""))

    def is_pal_sd_setting(self):
        return self.is_pal_active() and self.settings.pal_output in ("576p", "576i")

    def zoom_vstart_bounds(self):
        if self.is_pal_active():
            return (ZOOM_VSTART_MIN, PAL_ZOOM_VSTART_MAX, PAL_ZOOM_VSTART_DEFAULT, 2)
        return (ZOOM_VSTART_MIN, ZOOM_VSTART_MAX, ZOOM_VSTART_DEFAULT, 1)

    def _annotate_zoom_for_core(self, zoom):
        if zoom is None:
            return None
        vmin, vmax, vdef, vstep = self.zoom_vstart_bounds()
        out = dict(zoom, vstart_min=vmin, vstart_max=vmax, vstart_default=vdef, vstart_step_lines=vstep)
        if self.is_pal_active():
            vreq = int(zoom.get("vstart_requested", 0))
            vapp = int(zoom.get("vstart_applied", 0))
            out["pal_output_requested"] = ("576i" if (vreq & 1) else "576p") if vreq >= PAL_SD_VSTART_BASE else "720p"
            out["pal_output_applied"] = ("576i" if (vapp & 1) else "576p") if vapp >= PAL_SD_VSTART_BASE else "720p"
            out["pal_output"] = self.settings.pal_output
            out["pal_sd_hmode"] = self.settings.pal_sd_hmode
            out["pal_sd_aspect"] = self.settings.pal_sd_aspect
        return out

    def default_aspect_mode(self):
        if self.is_direct480_active():
            return self.settings.direct480_aspect
        if self.is_pal_sd_setting():
            return self.settings.pal_sd_aspect
        return self.settings.zoom_mode

    @staticmethod
    def _annotate_deint_for_core(deint, zoom, is_direct480, is_pal=False):
        if deint is not None and zoom is not None and deint.get("active"):
            vapp = zoom.get("vstart_applied", 0)
            if is_direct480 and (vapp & 1) == 1:
                return dict(deint, mode="480i")
            if is_pal and vapp >= PAL_SD_VSTART_BASE and (vapp & 1) == 1:
                return dict(deint, mode="576i")
        return deint

    def video_status_snapshot(self):
        """Return all video/audio hardware status fields for /api/status.

        Uses a single `video_snapshot` sysfs read when supported by the loaded
        endgame_audio_return.ko driver, falling back transparently to individual
        sysfs attributes on older driver builds or unit-test mocks.
        """
        if getattr(self, "_core_switching_event", None) is not None and self._core_switching_event.is_set():
            return dict(
                video_rate=None, rf_correction=None, video_dnr=None, video_cti=None,
                video_rf_eq=None, video_fm_wb=None, video_phase2=None, video_zoom=None,
                audio_telemetry=None, audio_mode=None, vbi=None, video_deint=None,
                video_osd=None, video_cc=None, video_edge_mask=None, video_wss=None,
                video_health=None, video_doc=None, disc_health=self.disc_health.summary(),
            )
        is_d480 = self.is_direct480_active()
        is_pal = self.is_pal_active()
        snap = self.read_video_snapshot()
        if snap is None:
            zoom = self._annotate_zoom_for_core(self.video_zoom())
            deint = self._annotate_deint_for_core(self.video_deint(), zoom, is_d480, is_pal=is_pal)
            video_active = (deint is None) or bool(deint.get("active", True))
            return dict(
                video_rate=self.video_rate(),
                rf_correction=self.switch_state(self.rf_correction_path),
                video_dnr=self.video_dnr(),
                video_cti=self.video_cti(),
                video_rf_eq=self.video_rf_eq(video_active=video_active),
                video_fm_wb=self.video_fm_wb(),
                video_phase2=self.video_phase2(),
                video_zoom=zoom,
                audio_telemetry=self.audio_telemetry(),
                audio_mode=self.audio_mode(),
                vbi=self._mask_vbi_if_idle(self.vbi(), video_active),
                video_deint=deint,
                video_osd=self.video_osd(),
                video_cc=self.video_cc(),
                video_edge_mask=self.video_edge_mask(),
                video_wss=self.video_wss(video_active=video_active),
                video_health=self.video_health(video_active=video_active),
                video_doc=self.video_doc(),
                disc_health=self.disc_health_summary(),
            )

        zoom = self._annotate_zoom_for_core(parse_zoom_text(snap.get("video_zoom")))
        deint = self._annotate_deint_for_core(parse_deint_text(snap.get("video_deint")), zoom, is_d480, is_pal=is_pal)
        video_active = (deint is None) or bool(deint.get("active", True))

        rf_eq = None
        if "video_rf_eq" in snap:
            with self.video_rf_eq_lock:
                try:
                    rf_eq = self._format_rf_eq_tel(parse_video_rf_eq_sysfs(snap["video_rf_eq"]), video_active=video_active)
                except ValueError:
                    rf_eq = None

        with self.video_cc_lock:
            video_cc = self._format_video_cc_from_en(parse_switch_text(snap.get("video_cc_en")))

        vbi = self._mask_vbi_if_idle(parse_vbi_sysfs(snap["vbi"]) if "vbi" in snap else None, video_active)
        wss = self._format_video_wss(parse_wss_sysfs(snap["video_wss"], pal=is_pal), video_active=video_active, pal=is_pal) if "video_wss" in snap else None
        health = self._format_video_health(parse_video_health_sysfs(snap["video_health"]), video_active=video_active) if "video_health" in snap else None

        return dict(
            video_rate=parse_switch_text(snap.get("video_rate")),
            rf_correction=parse_switch_text(snap.get("rf_correction")),
            video_dnr=parse_dnr_text(snap.get("video_dnr")),
            video_cti=parse_cti_text(snap.get("video_cti")),
            video_rf_eq=rf_eq,
            video_fm_wb=parse_switch_text(snap.get("video_fm_wb")),
            video_phase2=parse_phase2_text(snap.get("video_phase2")),
            video_zoom=zoom,
            audio_telemetry=self.audio_telemetry(),
            audio_mode=parse_audio_mode_text(snap.get("audio_mode")),
            vbi=vbi,
            video_deint=deint,
            video_osd=parse_switch_text(snap.get("video_osd")),
            video_cc=video_cc,
            video_edge_mask=parse_edge_mask_text(snap.get("video_edge_mask")),
            video_wss=wss,
            video_health=health,
            video_doc=parse_doc_text(snap.get("video_doc")),
            disc_health=self.disc_health_summary(snap=snap),
        )

    def ensure_osd_thread(self):
        with self._bg_thread_lock:
            if self._osd_thread is None or not self._osd_thread.is_alive():
                self._osd_stop.clear()
                self._osd_thread = threading.Thread(target=self._osd_loop, name="osd-refresh", daemon=True)
                self._osd_thread.start()

    def ensure_rf_eq_thread(self):
        with self._bg_thread_lock:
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
            if getattr(self, "_core_switching_event", None) is not None and self._core_switching_event.is_set():
                continue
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
                            hw_rfsic = 0 if self.is_pal_active() else self.settings.rfsic
                            try:
                                self.video_phase2_path.write_text(
                                    f"{hw_rfsic} {self.settings.yc_align} "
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
            hw_rfsic = 0 if self.is_pal_active() else self.settings.rfsic
            if (state["rfsic"] == hw_rfsic and
                    state["yc_align"] == self.settings.yc_align and
                    state["asym_iq"] == self.settings.asym_iq and
                    state["cfl"] == self.settings.cfl and
                    state["b5_wiener"] == self.settings.b5_wiener):
                return
            try:
                self.video_phase2_path.write_text(
                    f"{hw_rfsic} {self.settings.yc_align} "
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
            snap = self.read_video_snapshot()
            if snap is not None:
                deint = self._annotate_deint_for_core(
                    parse_deint_text(snap.get("video_deint")),
                    parse_zoom_text(snap.get("video_zoom")),
                    self.is_direct480_active(),
                    is_pal=self.is_pal_active(),
                )
                video_active = (deint is None) or bool(deint.get("active", True))
                vbi = self._mask_vbi_if_idle(parse_vbi_sysfs(snap["vbi"]) if "vbi" in snap else None, video_active)
                dnr = parse_dnr_text(snap.get("video_dnr"))
                cti = parse_cti_text(snap.get("video_cti"))
                doc = parse_doc_text(snap.get("video_doc"))
            else:
                deint = self.video_deint()
                video_active = (deint is None) or bool(deint.get("active", True))
                vbi = self._mask_vbi_if_idle(self.vbi(), video_active)
                dnr = self.video_dnr()
                cti = self.video_cti()
                doc = self.video_doc()
            notice = (
                getattr(self, "_osd_notice_text", None)
                if getattr(self, "_osd_notice_until", 0.0) > time.monotonic()
                else None
            )
            payload = render_osd_payload(
                vbi, deint, self.settings.status(),
                dnr, cti,
                web_address=web_address,
                doc=doc,
                notice=notice,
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
        payload = (
            self.ttx_decoder.render_osd_payload()
            if self.is_pal_active()
            else self.cc_decoder.render_osd_payload()
        )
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
            if self.is_pal_active():
                self.ttx_decoder.set_mode(self.settings.ttx_mode)
                want = 1 if self.settings.ttx_mode != "off" else 0
            else:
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
        snap = self.read_video_snapshot()
        if snap is not None:
            deint = parse_deint_text(snap.get("video_deint"))
        else:
            deint = self.video_deint()
        if deint is None:
            return True
        return bool(deint.get("active", True))

    def poll_video_cc(self):
        video_active = self._video_signal_active()
        is_pal = self.is_pal_active()
        with self.video_cc_lock:
            if is_pal:
                present = False
                changed = False
                now = time.monotonic()
                max_reads = 64 if self.settings.ttx_mode != "off" else 1
                got_any = False
                for _ in range(max_reads):
                    try:
                        raw = self.video_cc_path.read_text()
                    except OSError:
                        return
                    parsed = parse_video_cc_sysfs(raw)
                    if parsed is None:
                        break
                    got_any = True
                    p_flag, words = parsed
                    present = bool(p_flag and video_active)
                    if self.settings.ttx_mode != "off":
                        for is_start, b1, b2 in words:
                            if self.ttx_decoder.feed_word(is_start, b1, b2, now=now):
                                changed = True
                    if len(words) != 16:
                        break
                if not got_any:
                    return
                if self.settings.ttx_mode != "off":
                    if self.ttx_decoder.tick(present, now=now):
                        changed = True
                    if changed:
                        self.push_cc_cells(force=False)
                else:
                    self.ttx_decoder.present = present
                return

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

    def restore_video_wss(self):
        pal = self.is_pal_active()
        try:
            wss = parse_wss_sysfs(self.video_wss_path.read_text(), pal=pal)
        except OSError:
            return
        if wss is not None and self.settings.auto_squeeze:
            self.ensure_osd_thread()

    def poll_video_wss(self):
        pal = self.is_pal_active()
        try:
            wss = parse_wss_sysfs(self.video_wss_path.read_text(), pal=pal)
        except OSError:
            return
        if wss is None:
            return
        if not self._video_signal_active():
            wss = dict(wss, valid=False, is_squeeze=False)
        with self.video_zoom_lock:
            self._wss_last = wss
            if not self.settings.auto_squeeze:
                self._wss_squeeze_hits = 0
                self._wss_clear_hits = 0
                return
            if wss["valid"] and wss["is_squeeze"]:
                self._wss_squeeze_hits += 1
                self._wss_clear_hits = 0
                if self._wss_squeeze_hits >= 3 and not self._wss_auto_engaged and not self._wss_manual_override:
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
                    self._wss_manual_override = False
                    if self._wss_auto_engaged:
                        restore_mode = self.default_aspect_mode() if self._wss_saved_zoom_mode is None else self._wss_saved_zoom_mode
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
        snap = self.read_video_snapshot()
        if snap is not None:
            health = parse_video_health_sysfs(snap["video_health"]) if "video_health" in snap else None
            doc = parse_doc_text(snap.get("video_doc"))
            deint = self._annotate_deint_for_core(
                parse_deint_text(snap.get("video_deint")),
                parse_zoom_text(snap.get("video_zoom")),
                self.is_direct480_active(),
                is_pal=self.is_pal_active(),
            )
        else:
            try:
                health = parse_video_health_sysfs(self.video_health_path.read_text())
            except OSError:
                health = None
            doc = self.video_doc()
            deint = self.video_deint()
        video_active = (deint is None) or bool(deint.get("active", True))
        if health is not None:
            if not video_active:
                health = dict(health, ped_valid=False)
            with self.video_health_lock:
                self._video_health_last = health
                allow_auto_ire0 = video_active and self.settings.ire0_auto and not self.is_pal_active()
                target = self.auto_ire0_ctrl.observe(health, self.settings.ire0) if allow_auto_ire0 else None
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
                self.disc_health.pause_idle(health, doc=doc)
            else:
                if snap is not None:
                    phase2 = parse_phase2_text(snap.get("video_phase2"))
                    rf_eq = None
                    if "video_rf_eq" in snap:
                        with self.video_rf_eq_lock:
                            try:
                                rf_eq = self._format_rf_eq_tel(parse_video_rf_eq_sysfs(snap["video_rf_eq"]))
                            except ValueError:
                                rf_eq = None
                    vbi = parse_vbi_sysfs(snap["vbi"]) if "vbi" in snap else None
                else:
                    phase2 = self.video_phase2()
                    rf_eq = self.video_rf_eq()
                    vbi = self.vbi()
                if health is not None or phase2 is not None or rf_eq is not None or doc is not None:
                    self.disc_health.observe(
                        health=health,
                        phase2=phase2,
                        rf_eq=rf_eq,
                        vbi=vbi,
                        deint=deint,
                        audio=self.audio_telemetry(),
                        doc=doc,
                    )

    def restore_all_video_after_core_switch(self):
        """Reset cached OSD/CC/WSS/health state and re-apply saved video settings to a newly loaded core."""
        self._osd_last_payload = None
        self._osd_last_web_addr = None
        self._cc_last_payload = None
        self._video_health_last = None
        self._wss_squeeze_hits = 0
        self._wss_clear_hits = 0
        self._wss_auto_engaged = False
        self._wss_manual_override = False
        self._wss_saved_zoom_mode = None
        self._wss_last = None
        self.cc_decoder.reset()
        self.ttx_decoder.reset()
        self.rf_eq_ctrl.reset()
        self.auto_ire0_ctrl.reset()
        self.disc_health.reset()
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

    def _osd_loop(self):
        tick = 0
        while not self._osd_stop.wait(0.10):
            if getattr(self, "_core_switching_event", None) is not None and self._core_switching_event.is_set():
                continue
            tick += 1
            # Drain Line 21 CC / PAL WST Teletext FIFO at 10 Hz when enabled (or probe presence at 2 Hz)
            if self._active_subtitle_mode() != "off" or (tick % 5 == 0):
                self.poll_video_cc()
            # Poll Line 20 WSS & Auto-Squeeze LD controller at ~3.3 Hz
            if tick % 3 == 0:
                self.poll_video_wss()
            # Poll video_health at 2 Hz for Auto-IRE0 and log Disc Health timeline at 1 Hz
            if tick % 5 == 0:
                self.poll_video_health(log_sample=(tick % 10 == 0))
            # Check non-intrusive RF NTSC/PAL auto-standard detector every 1.5 s (zero-probe when steady locked)
            if tick % 15 == 0 and hasattr(self, "poll_auto_standard"):
                self.poll_auto_standard()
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

    def restore_video_doc(self):
        with self.video_doc_lock:
            state = self.doc_state(self.video_doc_path)
            if state is None or state["requested"] == self.settings.doc_mode:
                return
            try:
                self.video_doc_path.write_text(f"{self.settings.doc_mode}\n")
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

    def video_doc(self):
        return self.doc_state(self.video_doc_path)

    def video_fm_wb(self):
        return self.switch_state(self.video_fm_wb_path)

    def restore_video_zoom(self):
        with self.video_zoom_lock:
            state = self.zoom_state(self.video_zoom_path)
            if state is None:
                return
            if self.is_direct480_active():
                want_mode = self.settings.direct480_aspect
                want_vstart = (self.settings.direct480_hmode << 1) | self.settings.direct480_scan
            elif self.is_pal_active():
                if self.settings.pal_output in ("576p", "576i"):
                    want_mode = self.settings.pal_sd_aspect
                    want_vstart = PAL_SD_VSTART_BASE | (self.settings.pal_sd_hmode << 1) | (1 if self.settings.pal_output == "576i" else 0)
                else:
                    want_mode = self.settings.zoom_mode
                    want_vstart = self.settings.zoom_vstart_pal
            else:
                want_mode = self.settings.zoom_mode
                want_vstart = self.settings.zoom_vstart
            if state["mode_requested"] == want_mode and state["vstart_requested"] == want_vstart:
                return
            try:
                self.video_zoom_path.write_text(f"{want_mode} {want_vstart}\n")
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

    def video_rf_eq(self, *, video_active=True):
        with self.video_rf_eq_lock:
            try:
                tel = parse_video_rf_eq_sysfs(self.video_rf_eq_path.read_text())
            except (OSError, ValueError):
                return None
            return self._format_rf_eq_tel(tel, video_active=video_active)

    def audio_mode(self):
        return self.audio_mode_state(self.audio_mode_path)

    def vbi(self):
        try:
            return parse_vbi_sysfs(self.vbi_path.read_text())
        except OSError:
            return None

    def video_deint(self):
        deint = self.deint_state(self.video_deint_path)
        if deint is not None and (self.is_direct480_active() or self.is_pal_active()):
            return self._annotate_deint_for_core(
                deint, self.video_zoom(), self.is_direct480_active(), is_pal=self.is_pal_active()
            )
        return deint

    def video_osd(self):
        return self.switch_state(self.video_osd_path)

    def video_cc(self):
        with self.video_cc_lock:
            return self._format_video_cc_from_en(self.switch_state(self.video_cc_en_path))

    def video_edge_mask(self):
        return self.edge_mask_state(self.video_edge_mask_path)

    def video_wss(self, *, video_active=True):
        pal = self.is_pal_active()
        try:
            wss = parse_wss_sysfs(self.video_wss_path.read_text(), pal=pal)
        except OSError:
            return None
        return self._format_video_wss(wss, video_active=video_active, pal=pal)

    def video_health(self, *, video_active=True):
        try:
            health = parse_video_health_sysfs(self.video_health_path.read_text())
        except OSError:
            return None
        return self._format_video_health(health, video_active=video_active)

    def disc_health_summary(self, snap=None):
        s = self.disc_health.summary()
        has_hw = (
            s["samples"] > 0
            or self._video_health_last is not None
            or (snap is not None and any(k in snap for k in ("video_health", "video_phase2", "video_rf_eq")))
            or self.video_health_path.exists()
            or self.video_phase2_path.exists()
            or self.video_rf_eq_path.exists()
        )
        return s if has_hw else None

    @staticmethod
    def edge_mask_state(path):
        try:
            return parse_edge_mask_text(path.read_text())
        except OSError:
            return None

    @staticmethod
    def deint_state(path):
        try:
            return parse_deint_text(path.read_text())
        except OSError:
            return None

    @staticmethod
    def audio_mode_state(path):
        try:
            return parse_audio_mode_text(path.read_text())
        except OSError:
            return None

    @staticmethod
    def dnr_state(path):
        try:
            return parse_dnr_text(path.read_text())
        except OSError:
            return None

    @staticmethod
    def phase2_state(path):
        try:
            return parse_phase2_text(path.read_text())
        except OSError:
            return None

    @staticmethod
    def zoom_state(path):
        try:
            return parse_zoom_text(path.read_text())
        except OSError:
            return None

    @staticmethod
    def cti_state(path):
        try:
            return parse_cti_text(path.read_text())
        except OSError:
            return None

    @staticmethod
    def doc_state(path):
        try:
            return parse_doc_text(path.read_text())
        except OSError:
            return None

    @staticmethod
    def switch_state(path):
        try:
            return parse_switch_text(path.read_text())
        except OSError:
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
