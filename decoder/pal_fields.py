"""Full-physics 625/50 PAL LaserDisc interlaced RF field synthesizer (40 MSPS).

Models complete ITU-R BT.1700 System B/G/I & IEC 60857 PAL LaserDisc waveforms:
  - 625 lines/frame (312.5 lines/field, 50.000000 Hz, 2,560.0 RF samples/line @ 40 MSPS)
  - 5 pre-equalizing (2.35 us) + 5 broad VSYNC (27.3 us) + 5 post-equalizing (2.35 us) pulses
  - Swinging PAL colourburst (+135 deg / +225 deg V-switch, 5.60..7.85 us, 300 mV p-p = +-21.43 units)
  - Continuous 8-field Bruch subcarrier f_sc = 4,433,618.75 Hz (283.7516 * f_H)
  - Calibrated patterns: EBU 100/0/75/0 colour bars, 0.5..5.5 MHz multiburst, crosshatch,
    2:2 (25p) film cadence, 50i moving video, optional differential-phase Hanover-bar stress
  - Optional IEC 60857 Philips VBI (lines 16..18), ITU-R BT.1119 Line 23 14-bit PAL WSS,
    ITU-R BT.653 WST Teletext (6.9375 Mbit/s NRZ), PAL Analog FM audio (683.59 / 1066.41 kHz),
    and deterministic RF carrier dropouts.
"""
from __future__ import annotations

import numpy as np
from scipy import ndimage, signal

from decoder.video_deemphasis import coefficients
from decoder.video_fm import synthesize

FS = 40_000_000.0
FH_PAL = 15_625.0
H_PAL = FS / FH_PAL  # 2560.0 exact RF samples/line
FSC_PAL = 4_433_618.75  # (283.75 + 1/625) * 15625 Hz
SYNC_PAL = -300.0 / 700.0 * 100.0  # -42.857143 PAL units (-300 mV vs 700 mV peak white)
BURST_AMP_PAL = 150.0 / 700.0 * 100.0  # 21.428571 PAL units peak (300 mV p-p)
CARRIERS_PAL_AUDIO = (43.75 * FH_PAL, 68.25 * FH_PAL)  # 683,593.75 Hz, 1,066,406.25 Hz

# EBU 100/0/75/0 PAL colour bars: 100% white, then 75% Yel, Cyn, Grn, Mag, Red, Blu, 0% Blk
_EBU_RGB = np.array([
    [1.00, 1.00, 1.00],  # White (100%)
    [0.75, 0.75, 0.00],  # Yellow
    [0.00, 0.75, 0.75],  # Cyan
    [0.00, 0.75, 0.00],  # Green
    [0.75, 0.00, 0.75],  # Magenta
    [0.75, 0.00, 0.00],  # Red
    [0.00, 0.00, 0.75],  # Blue
    [0.00, 0.00, 0.00],  # Black
], dtype=np.float64)
_EBU_Y = 100.0 * (0.299 * _EBU_RGB[:, 0] + 0.587 * _EBU_RGB[:, 1] + 0.114 * _EBU_RGB[:, 2])
_EBU_U = 100.0 * 0.492111 * (_EBU_RGB[:, 2] - _EBU_Y / 100.0)
_EBU_V = 100.0 * 0.877283 * (_EBU_RGB[:, 0] - _EBU_Y / 100.0)


def _encode_philips_biphase_line(local_s: np.ndarray, word24: int) -> np.ndarray:
    """IEC 60857 24-bit Manchester biphase line (2.0 us/bit starting at 12.0 us, 0..75 units)."""
    out = np.zeros_like(local_s)
    for b_idx in range(24):
        bit = (word24 >> (23 - b_idx)) & 1
        t0 = 12.0e-6 + b_idx * 2.0e-6
        t_mid = t0 + 1.0e-6
        t1 = t0 + 2.0e-6
        # IEC 60857 Manchester: bit=1 is 0->1 rising at center; bit=0 is 1->0 falling at center
        first_hi = (bit == 0)
        second_hi = (bit == 1)
        if first_hi:
            out[(local_s >= t0) & (local_s < t_mid)] = 71.4  # 500 mV
        if second_hi:
            out[(local_s >= t_mid) & (local_s < t1)] = 71.4
    return out


def _encode_pal_wss_line23(local_s: np.ndarray, wss14: int) -> np.ndarray:
    """ITU-R BT.1119 / ETSI EN 300 294 PAL Line 23 14-bit WSS (5.0 MHz = 200 ns elements, 11.0 us start)."""
    # 29-element run-in + 24-element start code + 14 * 6-element biphase-L bits = 137 elements (27.4 us)
    run_in = [1, 1, 1, 1, 1, 0, 0, 0, 1, 1, 1, 0, 0, 0, 1, 1, 1, 0, 0, 0, 1, 1, 1, 0, 0, 0, 1, 1, 1]
    start_code = [0, 0, 0, 1, 1, 1, 1, 0, 0, 0, 1, 1, 1, 1, 0, 0, 0, 0, 0, 1, 1, 1, 1, 1]
    elems = list(run_in) + list(start_code)
    for b_idx in range(14):
        bit = (wss14 >> b_idx) & 1  # LSB b0 transmitted first per EN 300 294
        elems.extend([1, 1, 1, 0, 0, 0] if bit == 1 else [0, 0, 0, 1, 1, 1])
    elems_arr = np.asarray(elems, dtype=np.float64) * 71.4  # 0.5 V nominal WSS peak
    out = np.zeros_like(local_s)
    idx = np.floor((local_s - 11.0e-6) * 5_000_000.0).astype(int)
    valid = (idx >= 0) & (idx < len(elems_arr))
    out[valid] = elems_arr[idx[valid]]
    return out


def _encode_wst_teletext_line(local_s: np.ndarray, packet42: bytes) -> np.ndarray:
    """ITU-R BT.653 System B (WST) 6.9375 Mbit/s NRZ Teletext line (45 bytes starting at 10.2 us)."""
    assert len(packet42) == 42
    full = bytes([0x55, 0x55, 0x27]) + packet42  # 16-bit CRI (LSB-first 1010...) + 0x27 framing code
    bits = np.unpackbits(np.frombuffer(full, dtype=np.uint8), bitorder="little").astype(np.float64) * 66.0
    out = np.zeros_like(local_s)
    idx = np.floor((local_s - 10.2e-6) * 6_937_500.0).astype(int)
    valid = (idx >= 0) & (idx < len(bits))
    out[valid] = bits[idx[valid]]
    return out


def generate(
    *,
    fields: int = 4,
    pattern: str = "ebu_bars",
    jitter_us: float = 0.0,
    rate_ppm: float = 0.0,
    noise_rms: float = 0.0,
    diff_phase_deg: float = 0.0,
    missing_h: tuple[int, ...] = (),
    missing_vertical: tuple[tuple[int, int], ...] = (),
    vbi_words: dict[tuple[int, int], int] | None = None,
    wss_14bit: int | None = None,
    teletext_packets: dict[tuple[int, int], bytes] | None = None,
    analog_audio_tones_hz: tuple[float, float] | None = None,
    dropouts: tuple[tuple[int, int], ...] = (),
    seed: int = 1,
) -> dict:
    """Synthesize multi-field 625/50 PAL LaserDisc 10-bit unsigned RF at 40 MSPS.

    Starts with 16 lines of HSYNC/burst preroll; field 0 begins on the first pre-equalizing
    pulse (even parity, full HSYNC interval before EQ0 -> parity=0/1 alternating every 625 half-lines).
    """
    if not isinstance(fields, int) or not 1 <= fields <= 16:
        raise ValueError("fields must be in 1..16")
    if pattern not in ("ebu_bars", "multiburst", "crosshatch", "film_22", "video_50i", "flat_grey"):
        raise ValueError(f"unknown PAL pattern: {pattern}")
    if not np.isfinite(jitter_us) or not 0.0 <= jitter_us <= 2.0:
        raise ValueError("jitter_us must be in 0..2 us")
    if not np.isfinite(rate_ppm) or abs(rate_ppm) > 2000.0:
        raise ValueError("rate_ppm exceeds +-2000 ppm")

    missing_h_set = set(missing_h)
    missing_v_set = set(missing_vertical)

    # 33 half-lines (16.5 lines: ends 0.5 H after HSYNC -> ITU Field 1 / Top field first_eq at Line 623.5)
    # + 625 half-lines/field * fields + 32 half-lines postroll.
    pre_half = 33
    half_count = pre_half + 625 * fields + 32
    nominal = np.arange(half_count + 1, dtype=np.float64) * (H_PAL / 2.0)
    actual = nominal * (1.0 + rate_ppm * 1e-6) + jitter_us * 40.0 * np.sin(
        2.0 * np.pi * np.arange(half_count + 1) / 64.0
    )
    if np.any(np.diff(actual) <= 0):
        raise ValueError("non-monotonic time warp")

    n = np.arange(int(np.ceil(actual[-1])), dtype=np.float64)
    coordinate = np.interp(n, actual, nominal)
    line = np.floor(coordinate / H_PAL).astype(np.int64)
    local_s = (coordinate - line * H_PAL) / FS
    field = np.floor((coordinate - (pre_half * 0.5) * H_PAL) / (312.5 * H_PAL)).astype(np.int64)
    field_local = coordinate - (pre_half * 0.5) * H_PAL - field * (312.5 * H_PAL)
    # Match real ITU-R BT.1700 PAL LaserDiscs & ntsc_line_metadata(PAL_MODE=1):
    #   Field 0 (even, spatial_parity=0, Top): HSYNC of slot s is at first_eq + (s + 2.5)*H
    #     -> slots 15,16,17 = ITU Lines 16,17,18 (Philips VBI); slot 22 = ITU Line 23 (WSS + row 0); slots 22..309 = 288 rows.
    #   Field 1 (odd, spatial_parity=1, Bottom): HSYNC of slot s is at first_eq + (s + 3.0)*H
    #     -> slots 15,16,17 = ITU Lines 329,330,331 (Philips VBI); slots 22..309 = ITU Lines 336..623 (288 rows).
    slot_offset = np.where((field % 2) == 0, 2.5 * H_PAL, 3.0 * H_PAL)
    field_slot = np.floor((field_local - slot_offset) / H_PAL).astype(np.int64)

    y_base = np.zeros(len(n), dtype=np.float64)
    u_base = np.zeros(len(n), dtype=np.float64)
    v_base = np.zeros(len(n), dtype=np.float64)

    picture = (field >= 0) & (field < fields) & (field_slot >= 22) & (field_slot <= 309)
    active = picture & (local_s >= 10.5e-6) & (local_s < 62.5e-6)
    frac_x = np.clip((local_s - 10.5e-6) / 52.0e-6, 0.0, 0.999999)

    if pattern == "ebu_bars":
        bar_idx = np.floor(frac_x[active] * 8.0).astype(int)
        y_base[active] = _EBU_Y[bar_idx]
        u_base[active] = _EBU_U[bar_idx]
        v_base[active] = _EBU_V[bar_idx]
    elif pattern == "multiburst":
        # Pedestal 50 units + 6 packets: 0.5, 1.5, 2.5, 3.5, 4.5, 5.5 MHz (amplitude +-30 units)
        y_base[active] = 50.0
        freqs = np.array([0.5e6, 1.5e6, 2.5e6, 3.5e6, 4.5e6, 5.5e6])
        seg = np.floor(frac_x[active] * 7.0).astype(int)
        for k, fm in enumerate(freqs):
            m = seg == (k + 1)
            idx_a = np.flatnonzero(active)[m]
            y_base[idx_a] = 50.0 + 30.0 * np.sin(2.0 * np.pi * fm * (local_s[idx_a] - 10.5e-6))
    elif pattern == "crosshatch":
        # 16 vertical white lines + 12 horizontal white lines on 8% dark grey
        y_base[active] = 8.0
        gx = frac_x[active] * 16.0
        v_hit = np.abs(gx - np.rint(gx)) < 0.035
        frame_y = (field_slot[active] - 22) * 2 + (field[active] % 2)
        h_hit = (frame_y % 48 == 0) | (frame_y % 48 == 1)
        y_base[active] = np.where(v_hit | h_hit, 92.0, 8.0)
    elif pattern in ("film_22", "video_50i"):
        # Moving diagonal luminance + saturated chroma bar: steps every 2 fields in film_22, every 1 field in video_50i
        t_step = (field[active] // 2) if pattern == "film_22" else field[active]
        frame_y = (field_slot[active] - 22) * 2 + (field[active] % 2)
        phase_d = frac_x[active] * 6.0 + frame_y / 96.0 + t_step * 0.45
        band = (np.floor(phase_d).astype(int)) % 4
        y_lut = np.array([18.0, 82.0, 45.0, 65.0])
        u_lut = np.array([0.0, 0.0, 26.0, -24.0])
        v_lut = np.array([0.0, 0.0, -18.0, 30.0])
        y_base[active] = y_lut[band]
        u_base[active] = u_lut[band]
        v_base[active] = v_lut[band]
    elif pattern == "flat_grey":
        y_base[active] = 50.0

    # Optional VBI payloads (Philips lines 16..18 = slots 15..17, PAL WSS Line 23 = field%2==0 slot 22, Teletext)
    if vbi_words:
        for (fld, slt), word24 in vbi_words.items():
            m = (field == fld) & (field_slot == slt)
            if np.any(m):
                y_base[m] = _encode_philips_biphase_line(local_s[m], word24)
    if wss_14bit is not None:
        m_wss = (field >= 0) & (field < fields) & ((field % 2) == 0) & (field_slot == 22)
        if np.any(m_wss):
            y_base[m_wss] = _encode_pal_wss_line23(local_s[m_wss], wss_14bit)
    if teletext_packets:
        for (fld, slt), pkt42 in teletext_packets.items():
            m = (field == fld) & (field_slot == slt)
            if np.any(m):
                y_base[m] = _encode_wst_teletext_line(local_s[m], pkt42)

    # Sync & 5+5+5 equalizing/broad vertical pulses
    pulses = []
    for half in range(half_count):
        f_idx = (half - pre_half) // 625
        rel = (half - pre_half) % 625
        if 0 <= f_idx < fields and rel < 15:
            kind = 2 if (rel < 5 or rel >= 10) else 3
            width = (2.35 if kind == 2 else 27.30) * 40.0
            missing = (f_idx, rel) in missing_v_set
        elif half % 2 == 0:
            kind, width = 1, 4.70 * 40.0
            missing = (half // 2) in missing_h_set
        else:
            continue
        start = actual[half]
        stop = np.interp(nominal[half] + width, nominal, actual)
        if not missing:
            y_base[int(np.ceil(start)):int(np.ceil(stop))] = SYNC_PAL
        pulses.append((kind, float(start), float(stop), missing))

    # Smooth sync/luma edges (5.5 MHz PAL video bandwidth -> sigma = 2.2 samples @ 40 MSPS)
    y_smooth = ndimage.gaussian_filter1d(y_base, 2.2, mode="nearest")
    u_smooth = ndimage.gaussian_filter1d(u_base, 6.5, mode="nearest")
    v_smooth = ndimage.gaussian_filter1d(v_base, 6.5, mode="nearest")

    # PAL V-switch alternates +1 / -1 on every 64 us HSYNC line
    v_switch = np.where((line % 2) == 0, 1.0, -1.0)

    # Swinging PAL colourburst on non-VSYNC lines (slots >= 5 in active fields + preroll/postroll)
    burst_gate = ((field < 0) | (field >= fields) | ((field_slot >= 5) & (field_slot <= 309))) & (local_s >= 5.60e-6) & (local_s < 7.85e-6)
    burst_env = ndimage.gaussian_filter1d(burst_gate.astype(np.float64), 2.5, mode="nearest")

    # Continuous 8-field subcarrier phase + optional differential-phase distortion (proportional to Y)
    diff_rad = np.deg2rad(diff_phase_deg) * np.clip(y_smooth / 100.0, 0.0, 1.2)
    theta = 2.0 * np.pi * FSC_PAL * (coordinate / FS)
    # PAL burst is at 180 +- 45 deg (-U +- V, each component = BURST_AMP_PAL / sqrt(2))
    b_comp = BURST_AMP_PAL / np.sqrt(2.0)
    burst_wave = burst_env * (-b_comp * np.sin(theta) + v_switch * b_comp * np.cos(theta))
    chroma_wave = u_smooth * np.sin(theta + diff_rad) + v_switch * v_smooth * np.cos(theta + diff_rad)

    composite = y_smooth + burst_wave + chroma_wave

    # PAL 100/400 ns video pre-emphasis + 7.10 MHz / 8 kHz-per-unit FM modulation
    b_emp, a_emp = coefficients("PAL", FS, inverse=True)
    emphasized = signal.lfilter(b_emp, a_emp, composite)

    amp = np.full(len(emphasized), 0.72 if analog_audio_tones_hz else 0.80, dtype=np.float64)
    for d_start, d_len in dropouts:
        amp[max(0, d_start):min(len(amp), d_start + d_len)] = 0.02

    rf = synthesize(emphasized, system="PAL", sample_rate=FS, amplitude=amp, noise_rms=noise_rms, seed=seed)

    if analog_audio_tones_hz is not None:
        # Superimpose 683.59 kHz (L) & 1066.41 kHz (R) PAL Analog FM audio (+-45 kHz dev, -20 dBc)
        t_s = n / FS
        f_l, f_r = analog_audio_tones_hz
        dev = 45_000.0
        ph_l = 2.0 * np.pi * CARRIERS_PAL_AUDIO[0] * t_s - (dev / max(f_l, 1.0)) * np.cos(2.0 * np.pi * f_l * t_s)
        ph_r = 2.0 * np.pi * CARRIERS_PAL_AUDIO[1] * t_s - (dev / max(f_r, 1.0)) * np.cos(2.0 * np.pi * f_r * t_s)
        audio_rf = 42.0 * np.cos(ph_l) + 42.0 * np.cos(ph_r)
        rf = np.clip(np.rint(rf.astype(np.float64) + audio_rf), 0, 1023).astype(np.uint16)

    return dict(
        rf=rf,
        truth_composite=composite[:-1],
        truth_y=y_smooth[:-1],
        truth_u=u_smooth[:-1],
        truth_v=v_smooth[:-1],
        v_switch=v_switch[:-1],
        active=active[:-1],
        pulses=pulses,
        field_starts=actual[pre_half + np.arange(fields) * 625],
        settings=dict(
            fields=fields,
            pattern=pattern,
            jitter_us=jitter_us,
            rate_ppm=rate_ppm,
            noise_rms=noise_rms,
            diff_phase_deg=diff_phase_deg,
        ),
    )
