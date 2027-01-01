"""Real-time 40 MSPS LaserDisc RF NTSC/PAL standard detector & auto-switch controller.

Uses the compiled native C library (`rf_standard_detect.so`, < 3 ms on ARM64) when
available, with a deterministic pure-Python fallback for host unit testing.
"""
from __future__ import annotations

import cmath
import ctypes
import math
import os
from pathlib import Path
import struct
import time

STD_NAMES = {0: "none", 1: "ntsc", 2: "pal", 3: "unknown"}
RF_CAPTURE_DEVICE = "/dev/endgame-rf-capture"
_STATUS_STRUCT = struct.Struct("=4Q6I")
_IOCTL_START = 0x40085260
_IOCTL_STOP = 0x5261
_IOCTL_STATUS = 0x80000000 | (_STATUS_STRUCT.size << 16) | 0x5262


class _RfStdResult(ctypes.Structure):
    _fields_ = [
        ("standard", ctypes.c_int),
        ("confidence", ctypes.c_float),
        ("rms", ctypes.c_float),
        ("fm_snr_db", ctypes.c_float),
        ("band_ratio_db", ctypes.c_float),
        ("f_p5_mhz", ctypes.c_float),
        ("f_p20_mhz", ctypes.c_float),
        ("f_p85_mhz", ctypes.c_float),
        ("aud_ntsc_db", ctypes.c_float),
        ("aud_pal_db", ctypes.c_float),
        ("blocks_used", ctypes.c_int),
        ("valid_samples", ctypes.c_int),
    ]


_NATIVE_LIB = None
_NATIVE_TRIED = False


def _load_native():
    global _NATIVE_LIB, _NATIVE_TRIED
    if _NATIVE_TRIED:
        return _NATIVE_LIB
    _NATIVE_TRIED = True
    here = Path(__file__).resolve().parent
    env_dir = os.environ.get("ENDGAME_NATIVE_DIR")
    candidates = ([Path(env_dir) / "librf_std_detect.so"] if env_dir else []) + [
        here / "librf_std_detect.so",
        here.parent / "librf_std_detect.so",
        Path("/run/librf_std_detect.so"),
        Path("/run/endgame-ui/hps/librf_std_detect.so"),
        Path("/opt/endgame-boot/ethadc/librf_std_detect.so"),
    ]
    for path in candidates:
        if path.is_file():
            try:
                lib = ctypes.CDLL(str(path))
                lib.rf_detect_standard_u16.argtypes = [
                    ctypes.POINTER(ctypes.c_uint16), ctypes.c_size_t, ctypes.POINTER(_RfStdResult)
                ]
                lib.rf_detect_standard_u16.restype = ctypes.c_int
                lib.rf_detect_standard_ldrf.argtypes = [
                    ctypes.c_char_p, ctypes.c_size_t, ctypes.POINTER(_RfStdResult)
                ]
                lib.rf_detect_standard_ldrf.restype = ctypes.c_int
                lib.rf_detect_standard_lds10.argtypes = [
                    ctypes.c_char_p, ctypes.c_size_t, ctypes.POINTER(_RfStdResult)
                ]
                lib.rf_detect_standard_lds10.restype = ctypes.c_int
                _NATIVE_LIB = lib
                return lib
            except OSError:
                continue
    return None


def _result_to_dict(r: _RfStdResult) -> dict:
    return {
        "standard": STD_NAMES.get(int(r.standard), "unknown"),
        "confidence": round(float(r.confidence), 3),
        "rms": round(float(r.rms), 2),
        "fm_snr_db": round(float(r.fm_snr_db), 2),
        "band_ratio_db": round(float(r.band_ratio_db), 2),
        "f_p5_mhz": round(float(r.f_p5_mhz), 3),
        "f_p20_mhz": round(float(r.f_p20_mhz), 3),
        "f_p85_mhz": round(float(r.f_p85_mhz), 3),
        "aud_ntsc_db": round(float(r.aud_ntsc_db), 2),
        "aud_pal_db": round(float(r.aud_pal_db), 2),
        "blocks_used": int(r.blocks_used),
        "valid_samples": int(r.valid_samples),
    }


def _py_fft(vals: list[complex], invert: bool = False) -> list[complex]:
    n = len(vals)
    a = list(vals)
    j = 0
    for i in range(1, n):
        bit = n >> 1
        while j & bit:
            j ^= bit
            bit >>= 1
        j ^= bit
        if i < j:
            a[i], a[j] = a[j], a[i]
    length = 2
    sign = 1.0 if invert else -1.0
    while length <= n:
        ang = sign * 2.0 * math.pi / length
        wlen = complex(math.cos(ang), math.sin(ang))
        half = length // 2
        for i in range(0, n, length):
            w = 1.0 + 0.0j
            for k in range(half):
                u = a[i + k]
                v = a[i + k + half] * w
                a[i + k] = u + v
                a[i + k + half] = u - v
                w *= wlen
        length <<= 1
    if invert:
        inv = 1.0 / n
        return [x * inv for x in a]
    return a


def _py_classify_u16(samples) -> dict:
    """Pure-Python reference implementation matching rf_standard_detect.c."""
    fft_n = 4096
    fs_mhz = 40.0
    n_blocks = min(len(samples) // fft_n, 4)
    if n_blocks < 1:
        return {"standard": "unknown", "confidence": 0.0, "rms": 0.0, "fm_snr_db": 0.0,
                "band_ratio_db": 0.0, "f_p5_mhz": 0.0, "f_p20_mhz": 0.0, "f_p85_mhz": 0.0,
                "aud_ntsc_db": 0.0, "aud_pal_db": 0.0, "blocks_used": 0, "valid_samples": 0}
    used = [int(s) & 0x3FF for s in samples[: n_blocks * fft_n]]
    mean = sum(used) / len(used)
    rms = math.sqrt(sum((x - mean) ** 2 for x in used) / len(used))
    if rms < 6.0:
        return {"standard": "none", "confidence": 1.0, "rms": round(rms, 2), "fm_snr_db": 0.0,
                "band_ratio_db": 0.0, "f_p5_mhz": 0.0, "f_p20_mhz": 0.0, "f_p85_mhz": 0.0,
                "aud_ntsc_db": 0.0, "aud_pal_db": 0.0, "blocks_used": n_blocks, "valid_samples": 0}

    hann = [0.5 * (1.0 - math.cos(2.0 * math.pi * i / (fft_n - 1))) for i in range(fft_n)]
    bp = []
    for k in range(fft_n // 2 + 1):
        f = k * fs_mhz / fft_n
        if 5.4 <= f <= 10.4:
            g = 1.0
        elif 5.0 < f < 5.4:
            g = 0.5 * (1.0 - math.cos(math.pi * (f - 5.0) / 0.4))
        elif 10.4 < f < 10.8:
            g = 0.5 * (1.0 - math.cos(math.pi * (10.8 - f) / 0.4))
        else:
            g = 0.0
        bp.append(2.0 * g)

    psd = [0.0] * (fft_n // 2 + 1)
    hist_bins = 120
    hist = [0] * hist_bins
    hist_total = 0
    rad_to_mhz = fs_mhz / (2.0 * math.pi)

    for b in range(n_blocks):
        blk = used[b * fft_n : (b + 1) * fft_n]
        xw = _py_fft([complex((blk[i] - mean) * hann[i], 0.0) for i in range(fft_n)], invert=False)
        for k in range(fft_n // 2 + 1):
            psd[k] += xw[k].real ** 2 + xw[k].imag ** 2

        xu = _py_fft([complex(blk[i] - mean, 0.0) for i in range(fft_n)], invert=False)
        ana_f = [xu[k] * bp[k] if k <= fft_n // 2 else 0.0j for k in range(fft_n)]
        z = _py_fft(ana_f, invert=True)
        env = [0.0] * fft_n
        f_inst = [0.0] * fft_n
        env_sum = 0.0
        for i in range(64, fft_n - 64):
            e = z[i].real ** 2 + z[i].imag ** 2
            env[i] = e
            env_sum += e
            yr = z[i].real * z[i - 1].real + z[i].imag * z[i - 1].imag
            yi = z[i].imag * z[i - 1].real - z[i].real * z[i - 1].imag
            f_inst[i] = math.atan2(yi, yr) * rad_to_mhz
        env_thresh = 0.12 * (env_sum / (fft_n - 128))
        for i in range(96, fft_n - 96, 8):
            acc = 0.0
            good = 0
            for j in range(32):
                if env[i + j] >= env_thresh:
                    acc += f_inst[i + j]
                    good += 1
            if good >= 24:
                fm = acc / good
                bi = int(math.floor((fm - 5.0) / 0.05))
                if 0 <= bi < hist_bins:
                    hist[bi] += 1
                    hist_total += 1

    def fbin(f_mhz: float) -> int:
        return max(0, min(fft_n // 2, int(round(f_mhz * fft_n / fs_mhz))))

    def band_sum(lo: float, hi: float) -> float:
        return sum(psd[fbin(lo) : fbin(hi) + 1])

    def pct(p: float) -> float:
        if hist_total == 0:
            return 0.0
        target = int(hist_total * p)
        acc = 0
        for bi, c in enumerate(hist):
            acc += c
            if acc >= target:
                frac = (acc - target) / c if c else 0.5
                return 5.0 + (bi + (1.0 - frac)) * 0.05
        return 11.0

    e_fm = band_sum(5.50, 10.50)
    e_hi = band_sum(14.00, 18.00) * (5.0 / 4.0)
    fm_snr_db = 10.0 * math.log10((e_fm + 1e-12) / (e_hi + 1e-12))
    e_pal = band_sum(6.40, 7.45)
    e_ntsc = band_sum(8.05, 9.50)
    band_ratio_db = 10.0 * math.log10((e_ntsc + 1e-12) / (e_pal + 1e-12))
    f_p5, f_p20, f_p85 = pct(0.05), pct(0.20), pct(0.85)

    if fm_snr_db < 6.0 or hist_total < 100:
        std, conf = "none", 1.0
    else:
        ntsc_sync = 7.28 <= f_p5 <= 7.98
        pal_sync = 6.40 <= f_p5 <= 7.08
        ntsc_band = (band_ratio_db >= 1.5) or (f_p20 >= 7.75 and f_p85 >= 8.05)
        pal_band = (band_ratio_db <= -1.5) or (f_p20 <= 7.50 and f_p85 <= 8.15)
        if ntsc_sync and ntsc_band and not pal_sync:
            std = "ntsc"
            conf = 0.5 * min(1.0, abs(f_p5 - 7.18) / 0.42) + 0.5 * min(1.0, max(0.0, (band_ratio_db + 2.0) / 10.0))
        elif pal_sync and pal_band and not ntsc_sync:
            std = "pal"
            conf = 0.5 * min(1.0, abs(7.18 - f_p5) / 0.42) + 0.5 * min(1.0, max(0.0, (-band_ratio_db + 2.0) / 10.0))
        else:
            std, conf = "unknown", 0.0

    return {
        "standard": std,
        "confidence": round(conf, 3),
        "rms": round(rms, 2),
        "fm_snr_db": round(fm_snr_db, 2),
        "band_ratio_db": round(band_ratio_db, 2),
        "f_p5_mhz": round(f_p5, 3),
        "f_p20_mhz": round(f_p20, 3),
        "f_p85_mhz": round(f_p85, 3),
        "aud_ntsc_db": 0.0,
        "aud_pal_db": 0.0,
        "blocks_used": n_blocks,
        "valid_samples": hist_total,
    }


def classify_u16_samples(samples) -> dict:
    """Classify unpacked 10-bit 40 MSPS samples into ntsc / pal / none / unknown."""
    lib = _load_native()
    if lib is not None:
        buf = (ctypes.c_uint16 * len(samples))(*samples)
        res = _RfStdResult()
        if lib.rf_detect_standard_u16(buf, len(samples), ctypes.byref(res)) == 0:
            return _result_to_dict(res)
    return _py_classify_u16(samples)


def classify_ldrf_bytes(raw: bytes) -> dict:
    """Classify raw LDRF DMA block bytes from /dev/endgame-rf-capture."""
    lib = _load_native()
    if lib is not None:
        res = _RfStdResult()
        rc = lib.rf_detect_standard_ldrf(raw, len(raw), ctypes.byref(res))
        if rc == 0:
            return _result_to_dict(res)
        return {"standard": "unknown", "confidence": 0.0, "rms": 0.0, "fm_snr_db": 0.0,
                "band_ratio_db": 0.0, "f_p5_mhz": 0.0, "f_p20_mhz": 0.0, "f_p85_mhz": 0.0,
                "aud_ntsc_db": 0.0, "aud_pal_db": 0.0, "blocks_used": 0, "valid_samples": 0}
    # Pure-Python LDRF frame unpacker fallback
    out: list[int] = []
    pos = 0
    size = len(raw)
    while pos + 48 <= size and len(out) < 16384:
        tag = int.from_bytes(raw[pos : pos + 8], "little")
        if (tag >> 16) != 0x4C4452460001:
            pos += 8
            continue
        kind = tag & 0xFFFF
        count = int.from_bytes(raw[pos + 32 : pos + 40], "little")
        if kind not in (1, 2) or (kind == 1 and (count == 0 or count > 512)) or (kind == 2 and count != 0):
            pos += 8
            continue
        padded = (count + 3) & ~3
        frame_bytes = 56 + padded * 2
        if pos + frame_bytes > size:
            break
        if kind == 1:
            codes = raw[pos + 48 : pos + 48 + count * 2]
            for i in range(0, len(codes), 2):
                out.append((codes[i] | (codes[i + 1] << 8)) & 0x3FF)
        pos += frame_bytes
    return _py_classify_u16(out)


def classify_lds10_bytes(packed: bytes) -> dict:
    """Classify packed 10-bit .lds bytes (4 samples per 5 bytes)."""
    lib = _load_native()
    if lib is not None:
        res = _RfStdResult()
        if lib.rf_detect_standard_lds10(packed, len(packed), ctypes.byref(res)) == 0:
            return _result_to_dict(res)
    groups = min(len(packed) // 5, 4096)
    out: list[int] = []
    for g in range(groups):
        p = packed[g * 5 : g * 5 + 5]
        w = (p[0] << 32) | (p[1] << 24) | (p[2] << 16) | (p[3] << 8) | p[4]
        out.append((w >> 30) & 0x3FF)
        out.append((w >> 20) & 0x3FF)
        out.append((w >> 10) & 0x3FF)
        out.append(w & 0x3FF)
    return _py_classify_u16(out)


def _rf_capture_snapshot(fd: int) -> dict:
    import fcntl
    buf = bytearray(_STATUS_STRUCT.size)
    fcntl.ioctl(fd, _IOCTL_STATUS, buf)
    return dict(zip(
        ("session", "origin", "seen", "dropped", "flags", "sequence",
         "submitted", "completed", "consumed", "failed"),
        _STATUS_STRUCT.unpack(buf),
    ))


def capture_ldrf_blocks(
    device: str = RF_CAPTURE_DEVICE,
    *,
    max_blocks: int = 2,
    duration_ms: float = 3.5,
) -> bytes | None:
    """Capture a short non-intrusive LDRF snapshot from /dev/endgame-rf-capture.

    Returns None without disturbing anything if the device is absent or busy (e.g. recording/ETHADC).
    Always drains cleanly to EOF after STOP so the kernel driver stays cleanly unloadable.
    """
    if not hasattr(os, "O_NONBLOCK"):
        return None
    try:
        import fcntl
    except ImportError:
        return None
    try:
        fd = os.open(device, os.O_RDONLY | os.O_NONBLOCK)
    except OSError:
        return None

    chunks: list[bytes] = []
    started = False
    want_blocks = max(1, min(int(max_blocks), 6))
    try:
        prior = _rf_capture_snapshot(fd)
        if prior["flags"] not in (8, 9) or prior["failed"] or not (
            prior["submitted"] == prior["completed"] == prior["consumed"]
        ):
            return None
        session = time.monotonic_ns()
        fcntl.ioctl(fd, _IOCTL_START, struct.pack("=Q", session))
        started = True
        deadline = time.monotonic() + max(0.001, min(float(duration_ms), 25.0) / 1000.0)
        while time.monotonic() < deadline and len(chunks) < want_blocks:
            try:
                blk = os.read(fd, 262144)
            except BlockingIOError:
                time.sleep(0.0005)
                continue
            if not blk:
                break
            chunks.append(blk)
    except OSError:
        return None
    finally:
        if started:
            try:
                fcntl.ioctl(fd, _IOCTL_STOP)
            except OSError:
                pass
            drain_deadline = time.monotonic() + 2.0
            while time.monotonic() < drain_deadline:
                try:
                    blk = os.read(fd, 262144)
                except BlockingIOError:
                    time.sleep(0.001)
                    continue
                except OSError:
                    break
                if not blk:
                    break
                if len(chunks) < want_blocks:
                    chunks.append(blk)
        try:
            os.close(fd)
        except OSError:
            pass

    if not chunks:
        return None
    return b"".join(chunks)


def probe_live_rf_standard(device: str = RF_CAPTURE_DEVICE, duration_ms: float = 3.5) -> dict | None:
    """Capture ~3.5 ms (1-2 DMA blocks) non-intrusively from /dev/endgame-rf-capture and classify."""
    raw = capture_ldrf_blocks(device, max_blocks=2, duration_ms=duration_ms)
    if not raw:
        return None
    return classify_ldrf_bytes(raw)


class AutoStandardController:
    """Hysteretic, zero-steady-state-overhead NTSC/PAL auto-switch state machine.

    Rules:
    - Never probes when disabled, during steady verified locked playback, or within cooldown.
    - Probes when `video_active` is False (unlocked / wrong standard) OR once on a
      `False -> True` transition (new disc spin-up, in case the wrong core half-locked).
    - Requires `confirm_hits` consecutive high-confidence opposite-standard observations
      before recommending a live core switch (`pal` or `preferred_ntsc_core`).
    - Respects manual user core selection until the next disc change (`video_active` drops).
    """

    def __init__(
        self,
        *,
        confirm_hits: int = 2,
        min_confidence: float = 0.70,
        probe_interval_s: float = 1.5,
        cooldown_s: float = 12.0,
    ):
        self.confirm_hits = int(confirm_hits)
        self.min_confidence = float(min_confidence)
        self.probe_interval_s = float(probe_interval_s)
        self.cooldown_s = float(cooldown_s)
        self._verified_session = False
        self._last_video_active = False
        self._manual_hold = False
        self._last_probe_ts = 0.0
        self._cooldown_until = 0.0
        self._candidate_std: str | None = None
        self._candidate_hits = 0
        self.last_observation: dict | None = None
        self.last_detected_standard: str | None = None
        self.last_switch_message: str = ""

    def reset_for_switch(self, *, now: float | None = None, manual: bool = False, message: str = "") -> None:
        t = time.monotonic() if now is None else float(now)
        self._verified_session = False
        self._candidate_std = None
        self._candidate_hits = 0
        self._cooldown_until = t + self.cooldown_s
        self._manual_hold = bool(manual)
        if message:
            self.last_switch_message = message

    def should_probe(self, *, enabled: bool, video_active: bool, now: float | None = None) -> bool:
        t = time.monotonic() if now is None else float(now)
        if not video_active:
            # Disc stopped/ejected: clear steady-state lock and manual hold for next disc.
            self._verified_session = False
            self._manual_hold = False
            if self._last_video_active:
                self._candidate_std = None
                self._candidate_hits = 0
        elif not self._last_video_active:
            # New signal just appeared: force verification even if wrong core half-locks.
            self._verified_session = False
        self._last_video_active = bool(video_active)

        if not enabled or self._manual_hold or self._verified_session:
            return False
        if t < self._cooldown_until:
            return False
        if (t - self._last_probe_ts) < self.probe_interval_s:
            return False
        self._last_probe_ts = t
        return True

    def observe(
        self,
        obs: dict | None,
        *,
        active_is_pal: bool,
        preferred_ntsc_core: str = "ntsc",
        video_active: bool = False,
        now: float | None = None,
    ) -> str | None:
        """Process one RF probe result; returns target core name to switch to, or None."""
        t = time.monotonic() if now is None else float(now)
        if obs is None:
            return None
        self.last_observation = obs
        std = obs.get("standard", "unknown")
        conf = float(obs.get("confidence", 0.0))

        if std == "none":
            self.last_detected_standard = None
            self._candidate_std = None
            self._candidate_hits = 0
            self._verified_session = False
            return None

        if std not in ("ntsc", "pal") or conf < self.min_confidence:
            self._candidate_std = None
            self._candidate_hits = 0
            return None

        self.last_detected_standard = std
        active_std = "pal" if active_is_pal else "ntsc"
        if std == active_std:
            self._candidate_std = None
            self._candidate_hits = 0
            if video_active:
                self._verified_session = True
            return None

        # Opposite standard detected with high confidence!
        if self._candidate_std == std:
            self._candidate_hits += 1
        else:
            self._candidate_std = std
            self._candidate_hits = 1

        if self._candidate_hits >= self.confirm_hits:
            target = "pal" if std == "pal" else (preferred_ntsc_core if preferred_ntsc_core in ("ntsc", "direct480") else "ntsc")
            self.reset_for_switch(now=t, manual=False, message=f"Auto-detected {std.upper()} LaserDisc → {target}")
            return target
        return None
