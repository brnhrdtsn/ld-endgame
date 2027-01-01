"""Hardware video health parsing, Auto NTSC-J/US black setup, and Disc Health logger.

Stdlib-only module for DE25-Nano HPS dashboard (`hps/audio_web.py`).
"""
from collections import deque
import csv
from datetime import datetime, timezone
import io
import json
import threading
import time


def parse_video_health_sysfs(text):
    """Parse sysfs `video_health`: `<ped_valid> <ped_min_q2> <bin0> <bin75> <avi_wide> <do_sev> <do_runs>`."""
    try:
        parts = list(map(int, text.split()))
    except (ValueError, AttributeError):
        return None
    if len(parts) != 7:
        return None
    ped_valid, ped_min_q2, bin0, bin75, avi_wide, do_sev, do_runs = parts
    if (ped_valid not in (0, 1) or
            not (-128 <= ped_min_q2 <= 127) or
            not (0 <= bin0 <= 31) or
            not (0 <= bin75 <= 31) or
            avi_wide not in (0, 1) or
            not (0 <= do_sev <= 15) or
            not (0 <= do_runs <= 65535)):
        return None
    return dict(
        ped_valid=bool(ped_valid),
        ped_min_ire=round(ped_min_q2 / 4.0, 2),
        bin0_raw=bin0,
        bin75_raw=bin75,
        bin0_blocks=bin0 * 8,
        bin75_blocks=bin75 * 8,
        avi_wide=bool(avi_wide),
        avi_label="16:9 BT.601" if avi_wide else "4:3 BT.601",
        do_sev=do_sev,
        do_runs=do_runs,
    )


def parse_video_doc_sysfs(text):
    """Parse sysfs `video_doc`: `<mode_req> <mode_app> <temp_units> <spat_units>`."""
    try:
        parts = list(map(int, text.split()))
    except (ValueError, AttributeError):
        return None
    if len(parts) != 4:
        return None
    req, app, temp_u, spat_u = parts
    if req not in (0, 1, 2) or app not in (0, 1, 2) or not (0 <= temp_u <= 65535) or not (0 <= spat_u <= 65535):
        return None
    return dict(
        requested=req,
        applied=app,
        temp_units=temp_u,
        spat_units=spat_u,
    )


class AutoIre0Controller:
    """Hysteresis controller for automatic 7.5 IRE (US NTSC) vs 0 IRE (Japan NTSC-J) setup.

    Never switches on bright scenes that lack black pixels; requires `confirm_polls`
    consecutive unambiguous observations before changing the FPGA `ire0` setting.
    """

    def __init__(self, confirm_polls=5, min_blocks_raw=4):
        self.confirm_polls = max(1, int(confirm_polls))
        self.min_blocks_raw = max(1, int(min_blocks_raw))
        self.reset()

    def reset(self):
        self._j_hits = 0
        self._us_hits = 0
        self.detected = None  # None, 0 (US 7.5 IRE), or 1 (NTSC-J 0 IRE)
        self.state = "monitoring"

    def observe(self, health, current_ire0):
        """Process one `video_health` reading. Returns target ire0 (0 or 1) if a switch is requested, else None."""
        if not health or not health.get("ped_valid"):
            self._j_hits = max(0, self._j_hits - 1)
            self._us_hits = max(0, self._us_hits - 1)
            self.state = "waiting"
            return None

        ped = float(health["ped_min_ire"])
        b0 = int(health["bin0_raw"])
        b75 = int(health["bin75_raw"])

        # Clear 0 IRE (Japan NTSC-J): dark floor <= 3.0 IRE with strong 0-IRE block cluster
        if ped <= 3.0 and b0 >= self.min_blocks_raw and b0 > b75 * 2:
            self._j_hits += 1
            self._us_hits = 0
            if self._j_hits >= self.confirm_polls:
                self._j_hits = self.confirm_polls
                self.detected = 1
                self.state = "ntsc_j"
                return 1 if current_ire0 != 1 else None
            self.state = "checking_j"
            return None

        # Clear 7.5 IRE (US NTSC): dark floor in 4.5..10.5 IRE with strong 7.5-IRE cluster & negligible 0-IRE blocks
        if 4.5 <= ped <= 10.5 and b75 >= self.min_blocks_raw and b0 <= 1:
            self._us_hits += 1
            self._j_hits = 0
            if self._us_hits >= self.confirm_polls:
                self._us_hits = self.confirm_polls
                self.detected = 0
                self.state = "us_ntsc"
                return 0 if current_ire0 != 0 else None
            self.state = "checking_us"
            return None

        # Bright scene or ambiguous dark distribution: hold current setup safely
        self._j_hits = max(0, self._j_hits - 1)
        self._us_hits = max(0, self._us_hits - 1)
        self.state = "bright_hold" if ped > 10.5 else "holding"
        return None

    def status(self, current_ire0, last_health=None):
        return dict(
            state=self.state,
            detected=self.detected,
            applied_ire0=int(current_ire0),
            ped_valid=bool(last_health and last_health.get("ped_valid")),
            ped_min_ire=(last_health["ped_min_ire"] if last_health and last_health.get("ped_valid") else None),
        )


def _disc_grade(avg_do_rate, avg_noise_ire):
    if avg_do_rate is None and avg_noise_ire is None:
        return "Waiting"
    rate = avg_do_rate or 0.0
    noise = avg_noise_ire or 0.0
    if rate <= 2.0 and noise <= 1.8:
        return "Excellent"
    if rate <= 12.0 and noise <= 2.8:
        return "Good"
    if rate <= 40.0 and noise <= 4.0:
        return "Fair"
    return "Poor"


class DiscHealthLogger:
    """Bounded thread-safe LaserDisc condition & RF dropout timeline logger."""

    CSV_FIELDS = (
        "timestamp_utc",
        "elapsed_s",
        "chapter",
        "position",
        "dropouts_delta",
        "dropouts_per_sec",
        "dropout_severity",
        "noise_ire",
        "rho_db",
        "dphi_deg",
        "yc_shift_px",
        "ped_min_ire",
        "bwdif_fallbacks",
        "doc_temp_px_per_sec",
        "doc_spat_px_per_sec",
        "audio_source",
        "audio_errors",
    )

    def __init__(self, max_samples=7200):
        self.max_samples = max(10, int(max_samples))
        self.lock = threading.Lock()
        self.reset()

    def reset(self, now=None, wall_time=None):
        now = time.monotonic() if now is None else float(now)
        wall_time = time.time() if wall_time is None else float(wall_time)
        with self.lock:
            self._started_mono = now
            self._started_wall = wall_time
            self._last_mono = None
            self._active_duration_s = 0.0
            self._was_idle = False
            self._last_do_runs = None
            self._last_doc_temp_u = None
            self._last_doc_spat_u = None
            self._samples = deque(maxlen=self.max_samples)
            self._chapters = {}
            self._total_dropouts = 0
            self._total_doc_temp_px = 0
            self._total_doc_spat_px = 0
            self._last_doc_temp_rate = 0.0
            self._last_doc_spat_rate = 0.0
            self._total_samples = 0
            self._last_do_rate = 0.0
            self._peak_do_rate = 0.0
            self._last_do_sev = 0
            self._max_do_sev = 0
            self._noise_sum = 0.0
            self._noise_n = 0
            self._max_noise = None
            self._rho_abs_sum = 0.0
            self._rho_n = 0
            self._max_rho_abs = None
            self._last_health = None

    @staticmethod
    def _wrap_delta_16(cur, prev):
        if cur >= prev:
            return cur - prev
        if prev >= 60000 and cur < 5536:
            return (cur - prev) & 0xFFFF
        # Hardware video pipeline reset cleared counter back to 0.
        return cur

    def observe(self, *, now=None, wall_time=None, health=None, phase2=None,
                rf_eq=None, vbi=None, deint=None, audio=None, doc=None):
        now = time.monotonic() if now is None else float(now)
        wall_time = time.time() if wall_time is None else float(wall_time)
        with self.lock:
            if self._total_samples == 0:
                self._started_mono = now
                self._started_wall = wall_time
            self._last_health = health
            do_delta = 0
            do_rate = 0.0
            do_sev = 0
            ped_ire = None
            step_dt = 0.0
            if self._last_mono is not None and not self._was_idle:
                step_dt = max(0.0, now - self._last_mono)
                self._active_duration_s += step_dt
            elif self._was_idle and self._last_mono is not None:
                # First active poll after an idle pause represents ~1 poll interval of active video.
                step_dt = min(1.0, max(0.1, now - self._last_mono))
                self._active_duration_s += step_dt
            if health is not None:
                cur_runs = int(health["do_runs"]) & 0xFFFF
                do_sev = int(health["do_sev"])
                self._last_do_sev = do_sev
                if do_sev > self._max_do_sev:
                    self._max_do_sev = do_sev
                if health.get("ped_valid"):
                    ped_ire = float(health["ped_min_ire"])
                if self._last_do_runs is not None and self._last_mono is not None:
                    dt = max(0.1, step_dt if step_dt > 0.0 else (now - self._last_mono))
                    if cur_runs >= self._last_do_runs:
                        do_delta = cur_runs - self._last_do_runs
                    elif self._last_do_runs >= 60000 and cur_runs < 5536:
                        do_delta = (cur_runs - self._last_do_runs) & 0xFFFF
                    else:
                        # Hardware video pipeline reset cleared do_runs back to 0.
                        do_delta = cur_runs
                    do_rate = round(do_delta / dt, 2)
                    self._total_dropouts += do_delta
                    self._last_do_rate = do_rate
                    if do_rate > self._peak_do_rate:
                        self._peak_do_rate = do_rate
                else:
                    self._last_do_rate = 0.0
                self._last_do_runs = cur_runs
            doc_temp_rate = None
            doc_spat_rate = None
            if doc is not None:
                cur_tu = int(doc["temp_units"]) & 0xFFFF
                cur_su = int(doc["spat_units"]) & 0xFFFF
                if self._last_doc_temp_u is not None and self._last_mono is not None:
                    dt = max(0.1, step_dt if step_dt > 0.0 else (now - self._last_mono))
                    tu_d = self._wrap_delta_16(cur_tu, self._last_doc_temp_u)
                    su_d = self._wrap_delta_16(cur_su, self._last_doc_spat_u)
                    tp_px = tu_d * 16
                    sp_px = su_d * 16
                    self._total_doc_temp_px += tp_px
                    self._total_doc_spat_px += sp_px
                    doc_temp_rate = round(tp_px / dt, 1)
                    doc_spat_rate = round(sp_px / dt, 1)
                    self._last_doc_temp_rate = doc_temp_rate
                    self._last_doc_spat_rate = doc_spat_rate
                else:
                    doc_temp_rate = 0.0
                    doc_spat_rate = 0.0
                    self._last_doc_temp_rate = 0.0
                    self._last_doc_spat_rate = 0.0
                self._last_doc_temp_u = cur_tu
                self._last_doc_spat_u = cur_su
            self._last_mono = now
            self._was_idle = False

            noise_ire = float(phase2["b5_noise_ire"]) if phase2 and "b5_noise_ire" in phase2 else None
            yc_shift = float(phase2["yc_shift_px"]) if phase2 and "yc_shift_px" in phase2 else None
            rho_db = float(rf_eq["rho_db"]) if rf_eq and rf_eq.get("valid") else None
            dphi_deg = float(rf_eq["dphi_deg"]) if rf_eq and rf_eq.get("valid") else None
            bwdif = int(deint["bwdif_fallbacks"]) if deint and "bwdif_fallbacks" in deint else None
            audio_src = str(audio.get("source") or "") if audio else ""
            audio_err = int(audio["errors"]) if audio and "errors" in audio else None

            chapter = None
            position = ""
            if vbi:
                if vbi.get("chapter") is not None:
                    chapter = int(vbi["chapter"])
                cav_frame = vbi.get("cav_frame") if vbi.get("cav_frame") is not None else vbi.get("frame")
                if vbi.get("timecode"):
                    position = str(vbi["timecode"])
                elif cav_frame is not None:
                    position = f"F{int(cav_frame):05d}"

            if noise_ire is not None:
                self._noise_sum += noise_ire
                self._noise_n += 1
                self._max_noise = noise_ire if self._max_noise is None else max(self._max_noise, noise_ire)
            if rho_db is not None:
                arho = abs(rho_db)
                self._rho_abs_sum += arho
                self._rho_n += 1
                self._max_rho_abs = arho if self._max_rho_abs is None else max(self._max_rho_abs, arho)

            elapsed_s = round(max(0.0, self._active_duration_s), 1)
            ts_utc = datetime.fromtimestamp(wall_time, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
            sample = dict(
                timestamp_utc=ts_utc,
                elapsed_s=elapsed_s,
                chapter=chapter,
                position=position,
                dropouts_delta=do_delta,
                dropouts_per_sec=do_rate,
                dropout_severity=do_sev,
                noise_ire=noise_ire,
                rho_db=rho_db,
                dphi_deg=dphi_deg,
                yc_shift_px=yc_shift,
                ped_min_ire=ped_ire,
                bwdif_fallbacks=bwdif,
                doc_temp_px_per_sec=doc_temp_rate,
                doc_spat_px_per_sec=doc_spat_rate,
                audio_source=audio_src,
                audio_errors=audio_err,
            )
            self._samples.append(sample)
            self._total_samples += 1

            ch_key = f"Ch {chapter:02d}" if chapter is not None else "Unnumbered"
            ch = self._chapters.get(ch_key)
            if ch is None:
                ch = dict(
                    chapter=ch_key,
                    samples=0,
                    dropouts=0,
                    peak_dropouts_per_sec=0.0,
                    max_dropout_severity=0,
                    _noise_sum=0.0,
                    _noise_n=0,
                    max_noise_ire=None,
                    _rho_sum=0.0,
                    _rho_n=0,
                    first_position=position,
                    last_position=position,
                )
                self._chapters[ch_key] = ch
            ch["samples"] += 1
            ch["dropouts"] += do_delta
            if do_rate > ch["peak_dropouts_per_sec"]:
                ch["peak_dropouts_per_sec"] = do_rate
            if do_sev > ch["max_dropout_severity"]:
                ch["max_dropout_severity"] = do_sev
            if noise_ire is not None:
                ch["_noise_sum"] += noise_ire
                ch["_noise_n"] += 1
                ch["max_noise_ire"] = noise_ire if ch["max_noise_ire"] is None else max(ch["max_noise_ire"], noise_ire)
            if rho_db is not None:
                ch["_rho_sum"] += abs(rho_db)
                ch["_rho_n"] += 1
            if position:
                if not ch["first_position"]:
                    ch["first_position"] = position
                ch["last_position"] = position
            return sample

    def pause_idle(self, health=None, *, now=None, doc=None):
        """Hold logging while video is idle and resync the hardware dropout baseline."""
        now = time.monotonic() if now is None else float(now)
        with self.lock:
            self._last_health = health
            self._last_do_rate = 0.0
            self._last_do_sev = 0
            self._last_do_runs = (int(health["do_runs"]) & 0xFFFF) if health is not None else None
            self._last_doc_temp_rate = 0.0
            self._last_doc_spat_rate = 0.0
            if doc is not None:
                self._last_doc_temp_u = int(doc["temp_units"]) & 0xFFFF
                self._last_doc_spat_u = int(doc["spat_units"]) & 0xFFFF
            else:
                self._last_doc_temp_u = None
                self._last_doc_spat_u = None
            self._last_mono = now
            self._was_idle = True

    def _summary_locked(self):
        duration_s = round(max(0.0, self._active_duration_s), 1)
        avg_do = round(self._total_dropouts / max(1.0, duration_s), 2) if self._total_samples > 1 else (
            self._last_do_rate if self._total_samples == 1 else None
        )
        avg_noise = round(self._noise_sum / self._noise_n, 2) if self._noise_n else None
        avg_rho = round(self._rho_abs_sum / self._rho_n, 2) if self._rho_n else None
        return dict(
            samples=self._total_samples,
            retained_samples=len(self._samples),
            duration_s=duration_s,
            total_dropouts=self._total_dropouts,
            dropouts_per_sec=self._last_do_rate,
            avg_dropouts_per_sec=avg_do,
            peak_dropouts_per_sec=self._peak_do_rate,
            dropout_severity=self._last_do_sev,
            max_dropout_severity=self._max_do_sev,
            avg_noise_ire=avg_noise,
            max_noise_ire=round(self._max_noise, 2) if self._max_noise is not None else None,
            avg_rho_abs_db=avg_rho,
            max_rho_abs_db=round(self._max_rho_abs, 2) if self._max_rho_abs is not None else None,
            doc_temp_px_per_sec=self._last_doc_temp_rate,
            doc_spat_px_per_sec=self._last_doc_spat_rate,
            doc_total_temp_px=self._total_doc_temp_px,
            doc_total_spat_px=self._total_doc_spat_px,
            doc_temp_pct=(
                round(100.0 * self._total_doc_temp_px / (self._total_doc_temp_px + self._total_doc_spat_px), 1)
                if (self._total_doc_temp_px + self._total_doc_spat_px) > 0 else None
            ),
            chapters_logged=len(self._chapters),
            grade=_disc_grade(avg_do, avg_noise),
        )

    def summary(self):
        with self.lock:
            return self._summary_locked()

    def report_dict(self):
        with self.lock:
            chapters_out = []
            for ch in self._chapters.values():
                chapters_out.append(dict(
                    chapter=ch["chapter"],
                    samples=ch["samples"],
                    dropouts=ch["dropouts"],
                    peak_dropouts_per_sec=ch["peak_dropouts_per_sec"],
                    max_dropout_severity=ch["max_dropout_severity"],
                    avg_noise_ire=round(ch["_noise_sum"] / ch["_noise_n"], 2) if ch["_noise_n"] else None,
                    max_noise_ire=round(ch["max_noise_ire"], 2) if ch["max_noise_ire"] is not None else None,
                    avg_rho_abs_db=round(ch["_rho_sum"] / ch["_rho_n"], 2) if ch["_rho_n"] else None,
                    first_position=ch["first_position"],
                    last_position=ch["last_position"],
                ))
            return dict(
                format="ld-endgame-disc-health-v1",
                started_utc=datetime.fromtimestamp(self._started_wall, tz=timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
                summary=self._summary_locked(),
                chapters=chapters_out,
                samples=list(self._samples),
            )

    def to_json(self):
        return json.dumps(self.report_dict(), indent=2) + "\n"

    def to_csv(self):
        buf = io.StringIO()
        writer = csv.DictWriter(buf, fieldnames=self.CSV_FIELDS, lineterminator="\n")
        writer.writeheader()
        with self.lock:
            for row in self._samples:
                writer.writerow({k: ("" if row.get(k) is None else row.get(k)) for k in self.CSV_FIELDS})
        return buf.getvalue()
