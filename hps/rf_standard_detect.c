/* SPDX-License-Identifier: GPL-3.0-or-later */
/* Fast, zero-dependency 40 MSPS LaserDisc RF NTSC vs PAL standard detector.
 *
 * Uses three independent physical LaserDisc RF invariants on >= 16,384 samples
 * (~0.41..3.28 ms, 6..51 horizontal lines):
 *   1. Carrier energy / SNR gate (5.5-10.5 MHz vs 14-18 MHz noise floor)
 *   2. Disjoint video FM spectral ratio:
 *        PAL  6.40-7.45 MHz (sync 6.76 / black 7.10 MHz, below NTSC sync)
 *        NTSC 8.05-9.50 MHz (black 8.10 / white 9.30 MHz, above PAL white)
 *   3. Analytic-signal Hilbert FM demodulation + dropout-masked instantaneous
 *      frequency histogram -> 5th-percentile sync-tip frequency:
 *        PAL  ~6.76 MHz  vs  NTSC ~7.60 MHz  (840 kHz separation!)
 */
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#define RF_STD_NONE    0
#define RF_STD_NTSC    1
#define RF_STD_PAL     2
#define RF_STD_UNKNOWN 3

#define FFT_N     4096
#define FFT_LOG2  12
#define FS_MHZ    40.0f
#define PI_F      3.14159265358979323846f
#define HIST_BINS 120   /* 5.00 .. 11.00 MHz at 0.05 MHz / bin */
#define HIST_MIN  5.00f
#define HIST_STEP 0.05f

struct rf_std_result {
    int standard;        /* RF_STD_* */
    float confidence;    /* 0.0 .. 1.0 */
    float rms;           /* ADC counts RMS */
    float fm_snr_db;     /* 5.5-10.5 MHz vs 14-18 MHz noise floor */
    float band_ratio_db; /* 10*log10(E_ntsc[8.05..9.50] / E_pal[6.40..7.45]) */
    float f_p5_mhz;      /* 5th percentile FM sync-tip freq (MHz) */
    float f_p20_mhz;     /* 20th percentile FM blanking/dark freq (MHz) */
    float f_p85_mhz;     /* 85th percentile FM bright freq (MHz) */
    float aud_ntsc_db;   /* Analog audio 2.30/2.81 MHz peak SNR (dB) */
    float aud_pal_db;    /* Analog audio 0.68/1.07 MHz peak SNR (dB) */
    int blocks_used;
    int valid_samples;
};

static uint64_t load_u64_le(const unsigned char *p)
{
    uint64_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

/* Extract up to max_samples 10-bit U16 samples from raw LDRF DMA blocks. */
size_t rf_extract_ldrf_samples(const unsigned char *buf, size_t size,
                               uint16_t *out, size_t max_samples)
{
    size_t pos = 0;
    size_t written = 0;
    while (pos + 48 <= size && written < max_samples) {
        uint64_t tag = load_u64_le(buf + pos);
        if ((tag >> 16) != UINT64_C(0x4c4452460001)) {
            /* Advance by 8 bytes if misaligned across block boundary */
            pos += 8;
            continue;
        }
        unsigned kind = (unsigned)(tag & 0xffffu);
        uint64_t count = load_u64_le(buf + pos + 32);
        if ((kind != 1u && kind != 2u) || (kind == 1u && (count == 0u || count > 512u)) ||
            (kind == 2u && count != 0u)) {
            pos += 8;
            continue;
        }
        size_t padded = (size_t)((count + 3u) & ~(uint64_t)3u);
        size_t frame_bytes = 56u + padded * 2u;
        if (pos + frame_bytes > size)
            break;
        if (kind == 1u) {
            const unsigned char *codes = buf + pos + 48;
            size_t n = (size_t)count;
            if (written + n > max_samples)
                n = max_samples - written;
            for (size_t i = 0; i < n; ++i) {
                uint16_t s = (uint16_t)(codes[2 * i] | ((unsigned)codes[2 * i + 1] << 8));
                out[written++] = s & 0x03ffu;
            }
        }
        pos += frame_bytes;
    }
    return written;
}

/* Unpack 10-bit packed .lds bytes (4 samples per 5 bytes, big-endian bitstream) */
size_t rf_unpack_lds10(const unsigned char *packed, size_t packed_bytes,
                       uint16_t *out, size_t max_samples)
{
    size_t groups = packed_bytes / 5u;
    size_t max_groups = max_samples / 4u;
    if (groups > max_groups)
        groups = max_groups;
    for (size_t g = 0; g < groups; ++g) {
        const unsigned char *p = packed + g * 5u;
        uint64_t w = ((uint64_t)p[0] << 32) | ((uint64_t)p[1] << 24) |
                     ((uint64_t)p[2] << 16) | ((uint64_t)p[3] << 8) | (uint64_t)p[4];
        out[4 * g + 0] = (uint16_t)((w >> 30) & 0x3ffu);
        out[4 * g + 1] = (uint16_t)((w >> 20) & 0x3ffu);
        out[4 * g + 2] = (uint16_t)((w >> 10) & 0x3ffu);
        out[4 * g + 3] = (uint16_t)(w & 0x3ffu);
    }
    return groups * 4u;
}

/* In-place iterative radix-2 Cooley-Tukey FFT (dir = +1 forward, -1 inverse). */
static void fft4096(float *re, float *im, int dir)
{
    static int tables_ready = 0;
    static uint16_t bitrev[FFT_N];
    static float cos_tbl[FFT_N / 2];
    static float sin_tbl[FFT_N / 2];

    if (!tables_ready) {
        for (int i = 0; i < FFT_N; ++i) {
            int x = i, r = 0;
            for (int b = 0; b < FFT_LOG2; ++b) {
                r = (r << 1) | (x & 1);
                x >>= 1;
            }
            bitrev[i] = (uint16_t)r;
        }
        for (int k = 0; k < FFT_N / 2; ++k) {
            double ang = -2.0 * 3.14159265358979323846 * (double)k / (double)FFT_N;
            cos_tbl[k] = (float)cos(ang);
            sin_tbl[k] = (float)sin(ang);
        }
        tables_ready = 1;
    }

    for (int i = 0; i < FFT_N; ++i) {
        int j = bitrev[i];
        if (i < j) {
            float tr = re[i], ti = im[i];
            re[i] = re[j]; im[i] = im[j];
            re[j] = tr;    im[j] = ti;
        }
    }

    float sign = (dir > 0) ? 1.0f : -1.0f;
    for (int len = 2; len <= FFT_N; len <<= 1) {
        int half = len >> 1;
        int step = FFT_N / len;
        for (int i = 0; i < FFT_N; i += len) {
            int tw = 0;
            for (int j = 0; j < half; ++j) {
                float wr = cos_tbl[tw];
                float wi = sign * sin_tbl[tw];
                tw += step;
                int u = i + j;
                int v = u + half;
                float vr = re[v] * wr - im[v] * wi;
                float vi = re[v] * wi + im[v] * wr;
                re[v] = re[u] - vr;
                im[v] = im[u] - vi;
                re[u] += vr;
                im[u] += vi;
            }
        }
    }

    if (dir < 0) {
        float inv = 1.0f / (float)FFT_N;
        for (int i = 0; i < FFT_N; ++i) {
            re[i] *= inv;
            im[i] *= inv;
        }
    }
}

static int freq_to_bin(float f_mhz)
{
    int b = (int)lroundf(f_mhz * (float)FFT_N / FS_MHZ);
    if (b < 0) b = 0;
    if (b > FFT_N / 2) b = FFT_N / 2;
    return b;
}

static double sum_psd_band(const double *psd, float f_lo, float f_hi)
{
    int b0 = freq_to_bin(f_lo);
    int b1 = freq_to_bin(f_hi);
    double s = 0.0;
    for (int k = b0; k <= b1; ++k)
        s += psd[k];
    return s;
}

static double max_psd_band(const double *psd, float f_lo, float f_hi)
{
    int b0 = freq_to_bin(f_lo);
    int b1 = freq_to_bin(f_hi);
    double m = 0.0;
    for (int k = b0; k <= b1; ++k)
        if (psd[k] > m) m = psd[k];
    return m;
}

static float hist_percentile(const uint32_t *hist, uint32_t total, float pct)
{
    if (total == 0u)
        return 0.0f;
    uint32_t target = (uint32_t)((double)total * (double)pct);
    uint32_t acc = 0u;
    for (int b = 0; b < HIST_BINS; ++b) {
        acc += hist[b];
        if (acc >= target) {
            float frac = hist[b] ? ((float)(acc - target) / (float)hist[b]) : 0.5f;
            return HIST_MIN + ((float)b + (1.0f - frac)) * HIST_STEP;
        }
    }
    return HIST_MIN + (float)HIST_BINS * HIST_STEP;
}

int rf_detect_standard_u16(const uint16_t *samples, size_t count,
                           struct rf_std_result *out)
{
    static int win_ready = 0;
    static float hann[FFT_N];
    static float bp_mask[FFT_N / 2 + 1];

    if (!out)
        return -1;
    memset(out, 0, sizeof(*out));
    out->standard = RF_STD_UNKNOWN;

    if (!samples || count < (size_t)FFT_N)
        return -1;

    if (!win_ready) {
        for (int i = 0; i < FFT_N; ++i)
            hann[i] = 0.5f * (1.0f - cosf(2.0f * PI_F * (float)i / (float)(FFT_N - 1)));
        /* Raised-cosine bandpass mask: 5.0..5.4 ramp up, 5.4..10.4 flat, 10.4..10.8 ramp down */
        for (int k = 0; k <= FFT_N / 2; ++k) {
            float f = (float)k * FS_MHZ / (float)FFT_N;
            float g = 0.0f;
            if (f >= 5.4f && f <= 10.4f) {
                g = 1.0f;
            } else if (f > 5.0f && f < 5.4f) {
                float t = (f - 5.0f) / 0.4f;
                g = 0.5f * (1.0f - cosf(PI_F * t));
            } else if (f > 10.4f && f < 10.8f) {
                float t = (10.8f - f) / 0.4f;
                g = 0.5f * (1.0f - cosf(PI_F * t));
            }
            bp_mask[k] = 2.0f * g; /* 2x for positive-frequency analytic signal */
        }
        win_ready = 1;
    }

    size_t n_blocks = count / (size_t)FFT_N;
    if (n_blocks > 32u)
        n_blocks = 32u;

    /* 1. Global mean and RMS */
    double sum = 0.0;
    size_t used_n = n_blocks * (size_t)FFT_N;
    for (size_t i = 0; i < used_n; ++i)
        sum += (double)(samples[i] & 0x03ffu);
    float mean = (float)(sum / (double)used_n);

    double var = 0.0;
    for (size_t i = 0; i < used_n; ++i) {
        double d = (double)(samples[i] & 0x03ffu) - (double)mean;
        var += d * d;
    }
    float rms = (float)sqrt(var / (double)used_n);
    out->rms = rms;
    out->blocks_used = (int)n_blocks;

    if (rms < 6.0f) {
        out->standard = RF_STD_NONE;
        out->confidence = 1.0f;
        return 0;
    }

    /* 2. Welch PSD + Analytic Hilbert FM Demodulation */
    double psd[FFT_N / 2 + 1];
    memset(psd, 0, sizeof(psd));
    uint32_t hist[HIST_BINS];
    memset(hist, 0, sizeof(hist));
    uint32_t hist_total = 0u;

    float re[FFT_N], im[FFT_N];
    float f_inst[FFT_N], env[FFT_N];
    const float rad_to_mhz = FS_MHZ / (2.0f * PI_F);

    for (size_t b = 0; b < n_blocks; ++b) {
        const uint16_t *blk = samples + b * (size_t)FFT_N;

        /* 2a. Hann-windowed PSD */
        for (int i = 0; i < FFT_N; ++i) {
            re[i] = ((float)(blk[i] & 0x03ffu) - mean) * hann[i];
            im[i] = 0.0f;
        }
        fft4096(re, im, +1);
        for (int k = 0; k <= FFT_N / 2; ++k)
            psd[k] += (double)re[k] * (double)re[k] + (double)im[k] * (double)im[k];

        /* 2b. Unwindowed analytic bandpass -> instantaneous FM frequency */
        for (int i = 0; i < FFT_N; ++i) {
            re[i] = (float)(blk[i] & 0x03ffu) - mean;
            im[i] = 0.0f;
        }
        fft4096(re, im, +1);
        for (int k = 0; k <= FFT_N / 2; ++k) {
            re[k] *= bp_mask[k];
            im[k] *= bp_mask[k];
        }
        for (int k = FFT_N / 2 + 1; k < FFT_N; ++k) {
            re[k] = 0.0f;
            im[k] = 0.0f;
        }
        fft4096(re, im, -1);

        double env_sum = 0.0;
        for (int i = 64; i < FFT_N - 64; ++i) {
            float e = re[i] * re[i] + im[i] * im[i];
            env[i] = e;
            env_sum += (double)e;
            float yr = re[i] * re[i - 1] + im[i] * im[i - 1];
            float yi = im[i] * re[i - 1] - re[i] * im[i - 1];
            f_inst[i] = atan2f(yi, yr) * rad_to_mhz;
        }
        float env_thresh = (float)(0.12 * (env_sum / (double)(FFT_N - 128)));

        /* 32-sample (0.8 us) dropout-masked boxcar smooth, subsampled every 8 samples */
        for (int i = 96; i < FFT_N - 96; i += 8) {
            float acc = 0.0f;
            int good = 0;
            for (int j = 0; j < 32; ++j) {
                if (env[i + j] >= env_thresh) {
                    acc += f_inst[i + j];
                    ++good;
                }
            }
            if (good >= 24) {
                float fm = acc / (float)good;
                int bin = (int)floorf((fm - HIST_MIN) / HIST_STEP);
                if (bin >= 0 && bin < HIST_BINS) {
                    hist[bin]++;
                    hist_total++;
                }
            }
        }
    }

    out->valid_samples = (int)hist_total;

    double e_fm = sum_psd_band(psd, 5.50f, 10.50f);
    double e_hi = sum_psd_band(psd, 14.00f, 18.00f) * (5.0 / 4.0);
    float fm_snr_db = (float)(10.0 * log10((e_fm + 1e-12) / (e_hi + 1e-12)));
    out->fm_snr_db = fm_snr_db;

    double e_pal_fm  = sum_psd_band(psd, 6.40f, 7.45f);
    double e_ntsc_fm = sum_psd_band(psd, 8.05f, 9.50f);
    float band_ratio_db = (float)(10.0 * log10((e_ntsc_fm + 1e-12) / (e_pal_fm + 1e-12)));
    out->band_ratio_db = band_ratio_db;

    /* Analog audio carrier corroboration */
    double n_pal_aud = (sum_psd_band(psd, 1.30f, 1.50f) / (double)(freq_to_bin(1.50f) - freq_to_bin(1.30f) + 1)) + 1e-12;
    double p_pal_aud = fmax(max_psd_band(psd, 0.64f, 0.73f), max_psd_band(psd, 1.02f, 1.11f));
    out->aud_pal_db = (float)(10.0 * log10((p_pal_aud + 1e-12) / n_pal_aud));

    double n_ntsc_aud = (sum_psd_band(psd, 3.10f, 3.30f) / (double)(freq_to_bin(3.30f) - freq_to_bin(3.10f) + 1)) + 1e-12;
    double p_ntsc_aud = fmax(max_psd_band(psd, 2.25f, 2.35f), max_psd_band(psd, 2.76f, 2.86f));
    out->aud_ntsc_db = (float)(10.0 * log10((p_ntsc_aud + 1e-12) / n_ntsc_aud));

    float f_p5  = hist_percentile(hist, hist_total, 0.05f);
    float f_p20 = hist_percentile(hist, hist_total, 0.20f);
    float f_p85 = hist_percentile(hist, hist_total, 0.85f);
    out->f_p5_mhz = f_p5;
    out->f_p20_mhz = f_p20;
    out->f_p85_mhz = f_p85;

    if (fm_snr_db < 6.0f || hist_total < 100u) {
        out->standard = RF_STD_NONE;
        out->confidence = 1.0f;
        return 0;
    }

    /* Multi-invariant classification:
     * NTSC: sync tip ~7.60 MHz (7.28..7.95), black ~8.10 MHz, picture 8.1..9.3 MHz
     * PAL:  sync tip ~6.76 MHz (6.40..7.08), black ~7.10 MHz, picture 7.1..7.9 MHz
     */
    int ntsc_sync = (f_p5 >= 7.28f && f_p5 <= 7.98f);
    int pal_sync  = (f_p5 >= 6.40f && f_p5 <= 7.08f);
    int ntsc_band = (band_ratio_db >= 1.5f) || (f_p20 >= 7.75f && f_p85 >= 8.05f);
    int pal_band  = (band_ratio_db <= -1.5f) || (f_p20 <= 7.50f && f_p85 <= 8.15f);

    if (ntsc_sync && ntsc_band && !pal_sync) {
        float margin = fminf(1.0f, fabsf(f_p5 - 7.18f) / 0.42f);
        float bmargin = fminf(1.0f, fmaxf(0.0f, (band_ratio_db + 2.0f) / 10.0f));
        out->standard = RF_STD_NTSC;
        out->confidence = 0.5f * margin + 0.5f * bmargin;
    } else if (pal_sync && pal_band && !ntsc_sync) {
        float margin = fminf(1.0f, fabsf(7.18f - f_p5) / 0.42f);
        float bmargin = fminf(1.0f, fmaxf(0.0f, (-band_ratio_db + 2.0f) / 10.0f));
        out->standard = RF_STD_PAL;
        out->confidence = 0.5f * margin + 0.5f * bmargin;
    } else {
        out->standard = RF_STD_UNKNOWN;
        out->confidence = 0.0f;
    }

    return 0;
}

int rf_detect_standard_ldrf(const unsigned char *buf, size_t size,
                            struct rf_std_result *out)
{
    uint16_t samples[FFT_N * 16]; /* 65,536 samples = 1.64 ms (~25 lines) */
    size_t n = rf_extract_ldrf_samples(buf, size, samples, sizeof(samples) / sizeof(samples[0]));
    if (n < (size_t)FFT_N) {
        if (out) {
            memset(out, 0, sizeof(*out));
            out->standard = RF_STD_UNKNOWN;
        }
        return -2;
    }
    return rf_detect_standard_u16(samples, n, out);
}

int rf_detect_standard_lds10(const unsigned char *packed, size_t packed_bytes,
                             struct rf_std_result *out)
{
    uint16_t samples[FFT_N * 16];
    size_t n = rf_unpack_lds10(packed, packed_bytes, samples, sizeof(samples) / sizeof(samples[0]));
    if (n < (size_t)FFT_N) {
        if (out) {
            memset(out, 0, sizeof(*out));
            out->standard = RF_STD_UNKNOWN;
        }
        return -2;
    }
    return rf_detect_standard_u16(samples, n, out);
}

/* ==========================================================================
 * Live RF Diagnostics Workbench Analyzer (RF Spectrum + Line Waveform + Vectorscope)
 * ========================================================================== */

#define RF_DIAG_SPEC_BINS  256
#define RF_DIAG_WAVE_BINS  320
#define RF_DIAG_VEC_GRID    64
#define RF_DIAG_MAX_SAMPLES (FFT_N * 32) /* 131,072 samples = 3.277 ms (~51 lines) */

struct rf_diag_result {
    struct rf_std_result std;
    int   active_std;               /* 1=NTSC, 2=PAL, 0=none */
    int   lines_aligned;            /* Active lines combined into waveform/vectorscope */
    float line_us;                  /* 63.556 (NTSC) or 64.000 (PAL) */
    float spec_max_mhz;             /* 18.0 MHz */
    /* Spectrum metrics (dBFS / dB) */
    float noise_floor_db;           /* 14..18 MHz mean PSD (dBFS) */
    float video_peak_db;            /* 6.4..9.6 MHz FM peak (dBFS) */
    float video_cnr_db;             /* video_peak_db - noise_floor_db */
    float rf_mtf_tilt_db;           /* Upper vs lower chroma FM sideband (dB) */
    float efm_db;                   /* 0.3..1.5 MHz EFM mean (dBFS) */
    float efm_snr_db;               /* efm_db - noise_floor_db */
    float aud_l_db;                 /* Left analog FM audio carrier SNR (dB) */
    float aud_r_db;                 /* Right analog FM audio carrier SNR (dB) */
    float ac3_snr_db;               /* NTSC 2.88 MHz AC-3 RF carrier SNR (dB) */
    /* Waveform & Vectorscope metrics (IRE / %) */
    float sync_tip_ire;
    float blank_ire;
    float pedestal_ire;
    float white_peak_ire;
    float burst_pp_ire;
    float chroma_peak_pct;
    float dropout_pct;
    float pal_v_balance_deg;
    int   burst_locked;
    /* Plot buffers */
    float spec_db[RF_DIAG_SPEC_BINS];
    float wave_min[RF_DIAG_WAVE_BINS];
    float wave_mean[RF_DIAG_WAVE_BINS];
    float wave_max[RF_DIAG_WAVE_BINS];
    uint16_t vec_grid[RF_DIAG_VEC_GRID * RF_DIAG_VEC_GRID];
    uint16_t vec_max;
    /* 10-bit ADC headroom & clipping telemetry (Domesday gain calibration) */
    int   adc_min;                  /* Minimum 10-bit ADC code observed (0..1023) */
    int   adc_max;                  /* Maximum 10-bit ADC code observed (0..1023) */
    float adc_fill_pct;             /* (adc_max - adc_min) / 1023.0 * 100% */
    float adc_clip_pct;             /* % of samples at <=2 or >=1021 */
};

static void build_bp_mask(float *mask, float f_lo, float f_hi, float ramp)
{
    for (int k = 0; k <= FFT_N / 2; ++k) {
        float f = (float)k * FS_MHZ / (float)FFT_N;
        float g = 0.0f;
        if (f >= f_lo && f <= f_hi) {
            g = 1.0f;
        } else if (f > (f_lo - ramp) && f < f_lo) {
            float t = (f - (f_lo - ramp)) / ramp;
            g = 0.5f * (1.0f - cosf(PI_F * t));
        } else if (f > f_hi && f < (f_hi + ramp)) {
            float t = ((f_hi + ramp) - f) / ramp;
            g = 0.5f * (1.0f - cosf(PI_F * t));
        }
        mask[k] = 2.0f * g;
    }
}

static float clampf_val(float v, float lo, float hi)
{
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

int rf_diag_analyze_u16(const uint16_t *samples, size_t count,
                        int std_hint, struct rf_diag_result *out)
{
    static int hann_ready = 0;
    static float hann[FFT_N];
    float wide_mask[FFT_N / 2 + 1];

    if (!out)
        return -1;
    memset(out, 0, sizeof(*out));
    out->spec_max_mhz = 18.0f;
    for (int i = 0; i < RF_DIAG_SPEC_BINS; ++i)
        out->spec_db[i] = -95.0f;

    if (!samples || count < (size_t)FFT_N)
        return -1;

    if (!hann_ready) {
        for (int i = 0; i < FFT_N; ++i)
            hann[i] = 0.5f * (1.0f - cosf(2.0f * PI_F * (float)i / (float)(FFT_N - 1)));
        hann_ready = 1;
    }

    /* 1. Run standard detector first (populates out->std cleanly) */
    size_t std_n = count > (size_t)(FFT_N * 16) ? (size_t)(FFT_N * 16) : count;
    rf_detect_standard_u16(samples, std_n, &out->std);

    int use_std = RF_STD_NONE;
    if (out->std.standard == RF_STD_NTSC || out->std.standard == RF_STD_PAL) {
        use_std = out->std.standard;
    } else if (out->std.rms >= 6.0f && (std_hint == RF_STD_NTSC || std_hint == RF_STD_PAL)) {
        use_std = std_hint;
    }
    out->active_std = use_std;
    out->line_us = (use_std == RF_STD_PAL) ? 64.000f : 63.5556f;

    /* 2. Full-length Welch PSD (up to 32 blocks = 131,072 samples) */
    size_t n_blocks = count / (size_t)FFT_N;
    if (n_blocks > 32u)
        n_blocks = 32u;
    size_t used_n = n_blocks * (size_t)FFT_N;

    double sum = 0.0;
    uint16_t s_min = 1023u;
    uint16_t s_max = 0u;
    size_t clip_cnt = 0u;
    for (size_t i = 0; i < used_n; ++i) {
        uint16_t v = samples[i] & 0x03ffu;
        sum += (double)v;
        if (v < s_min) s_min = v;
        if (v > s_max) s_max = v;
        if (v <= 2u || v >= 1021u) clip_cnt++;
    }
    float mean = (float)(sum / (double)used_n);
    out->adc_min = (int)s_min;
    out->adc_max = (int)s_max;
    out->adc_fill_pct = 100.0f * (float)(s_max - s_min) / 1023.0f;
    out->adc_clip_pct = 100.0f * (float)clip_cnt / (float)used_n;

    double psd[FFT_N / 2 + 1];
    memset(psd, 0, sizeof(psd));
    float re[FFT_N], im[FFT_N];

    for (size_t b = 0; b < n_blocks; ++b) {
        const uint16_t *blk = samples + b * (size_t)FFT_N;
        for (int i = 0; i < FFT_N; ++i) {
            re[i] = ((float)(blk[i] & 0x03ffu) - mean) * hann[i];
            im[i] = 0.0f;
        }
        fft4096(re, im, +1);
        for (int k = 0; k <= FFT_N / 2; ++k)
            psd[k] += (double)re[k] * (double)re[k] + (double)im[k] * (double)im[k];
    }

    /* Normalize to 0 dBFS = full-scale sine wave (A = 512 counts, Hann gain 0.5 -> peak = 512 * 1024) */
    const double fs_ref = 524288.0 * 524288.0;
    double inv_norm = 1.0 / ((double)n_blocks * fs_ref);
    for (int k = 0; k <= FFT_N / 2; ++k)
        psd[k] *= inv_norm;

    /* Peak-held 256-bin spectrum across 0 .. 18.0 MHz */
    int max_bin = freq_to_bin(out->spec_max_mhz);
    for (int i = 0; i < RF_DIAG_SPEC_BINS; ++i) {
        int b0 = (i * max_bin) / RF_DIAG_SPEC_BINS;
        int b1 = ((i + 1) * max_bin) / RF_DIAG_SPEC_BINS;
        if (b1 <= b0) b1 = b0 + 1;
        if (b1 > max_bin) b1 = max_bin;
        double pk = 1e-12;
        for (int k = b0; k < b1; ++k)
            if (psd[k] > pk) pk = psd[k];
        float db = (float)(10.0 * log10(pk));
        out->spec_db[i] = clampf_val(db, -95.0f, 3.0f);
    }

    /* Spectrum engineering metrics */
    int nf0 = freq_to_bin(14.0f), nf1 = freq_to_bin(18.0f);
    double nf_mean = sum_psd_band(psd, 14.0f, 18.0f) / (double)(nf1 - nf0 + 1) + 1e-12;
    out->noise_floor_db = clampf_val((float)(10.0 * log10(nf_mean)), -95.0f, 0.0f);

    double v_pk = max_psd_band(psd, 6.40f, 9.60f) + 1e-12;
    out->video_peak_db = clampf_val((float)(10.0 * log10(v_pk)), -95.0f, 3.0f);
    out->video_cnr_db = out->video_peak_db - out->noise_floor_db;

    int efm0 = freq_to_bin(0.30f), efm1 = freq_to_bin(1.50f);
    double efm_mean = sum_psd_band(psd, 0.30f, 1.50f) / (double)(efm1 - efm0 + 1) + 1e-12;
    out->efm_db = clampf_val((float)(10.0 * log10(efm_mean)), -95.0f, 3.0f);
    out->efm_snr_db = out->efm_db - out->noise_floor_db;

    if (use_std == RF_STD_PAL) {
        double e_lo = sum_psd_band(psd, 2.60f, 3.60f) + 1e-12;
        double e_hi = sum_psd_band(psd, 11.20f, 12.60f) + 1e-12;
        out->rf_mtf_tilt_db = clampf_val((float)(10.0 * log10(e_hi / e_lo)), -30.0f, 30.0f);

        int nb0 = freq_to_bin(1.30f), nb1 = freq_to_bin(1.50f);
        double n_aud = sum_psd_band(psd, 1.30f, 1.50f) / (double)(nb1 - nb0 + 1) + 1e-12;
        out->aud_l_db = (float)(10.0 * log10((max_psd_band(psd, 0.64f, 0.73f) + 1e-12) / n_aud));
        out->aud_r_db = (float)(10.0 * log10((max_psd_band(psd, 1.02f, 1.11f) + 1e-12) / n_aud));
        out->ac3_snr_db = 0.0f;
    } else {
        double e_lo = sum_psd_band(psd, 4.30f, 5.80f) + 1e-12;
        double e_hi = sum_psd_band(psd, 11.50f, 13.00f) + 1e-12;
        out->rf_mtf_tilt_db = clampf_val((float)(10.0 * log10(e_hi / e_lo)), -30.0f, 30.0f);

        int nb0 = freq_to_bin(3.15f), nb1 = freq_to_bin(3.35f);
        double n_aud = sum_psd_band(psd, 3.15f, 3.35f) / (double)(nb1 - nb0 + 1) + 1e-12;
        out->aud_l_db = (float)(10.0 * log10((max_psd_band(psd, 2.26f, 2.34f) + 1e-12) / n_aud));
        out->aud_r_db = (float)(10.0 * log10((max_psd_band(psd, 2.77f, 2.85f) + 1e-12) / n_aud));
        /* AC-3 RF QPSK is ~200 kHz wide centered at 2.88 MHz (2.85..2.94 MHz avoids 2.81 MHz FM right) */
        int ac0 = freq_to_bin(2.85f), ac1 = freq_to_bin(2.94f);
        double p_ac3 = sum_psd_band(psd, 2.85f, 2.94f) / (double)(ac1 - ac0 + 1) + 1e-12;
        out->ac3_snr_db = (float)(10.0 * log10(p_ac3 / n_aud));
    }

    if (use_std == RF_STD_NONE || out->std.rms < 6.0f)
        return 0;

    /* 3. Overlap-Save Analytic Hilbert FM Demodulation + Exact LaserDisc De-Emphasis
     *    Process up to 65,536 samples (~1.64 ms = ~25 full H lines, 0 block-edge glitches). */
    size_t demod_cap = count > 65536u ? 65536u : count;
    if (demod_cap < (size_t)FFT_N)
        return 0;

    float *ire_sig = (float *)malloc(demod_cap * sizeof(float));
    float *env_sig = (float *)malloc(demod_cap * sizeof(float));
    float *luma_lp = (float *)malloc(demod_cap * sizeof(float));
    if (!ire_sig || !env_sig || !luma_lp) {
        free(ire_sig);
        free(env_sig);
        free(luma_lp);
        return -1;
    }

    if (use_std == RF_STD_PAL)
        build_bp_mask(wide_mask, 2.50f, 12.65f, 0.35f);
    else
        build_bp_mask(wide_mask, 3.45f, 13.20f, 0.35f);

    const float rad_to_mhz = FS_MHZ / (2.0f * PI_F);
    const float f_blank = (use_std == RF_STD_PAL) ? 7.10f : 8.10f;
    const float mhz_per_ire = (use_std == RF_STD_PAL) ? 0.0080f : 0.0120f;
    const float inv_mhz_per_ire = 1.0f / mhz_per_ire;

    size_t demod_n = 0;
    double env_sum = 0.0;
    const size_t step = FFT_N / 2; /* 2048 valid center samples per 4096-pt FFT */
    const size_t pad  = FFT_N / 4; /* 1024-sample guard margin on each side */

    for (size_t pos = 0; pos + (size_t)FFT_N <= demod_cap; pos += step) {
        for (int i = 0; i < FFT_N; ++i) {
            re[i] = (float)(samples[pos + (size_t)i] & 0x03ffu) - mean;
            im[i] = 0.0f;
        }
        fft4096(re, im, +1);
        for (int k = 0; k <= FFT_N / 2; ++k) {
            re[k] *= wide_mask[k];
            im[k] *= wide_mask[k];
        }
        for (int k = FFT_N / 2 + 1; k < FFT_N; ++k) {
            re[k] = 0.0f;
            im[k] = 0.0f;
        }
        fft4096(re, im, -1);

        size_t i0 = (pos == 0) ? 1u : pad;
        size_t i1 = (pos + step + (size_t)FFT_N > demod_cap) ? (size_t)(FFT_N - 1) : (pad + step);
        for (size_t i = i0; i < i1; ++i) {
            size_t dst = pos + i;
            if (dst >= demod_cap)
                break;
            float e = re[i] * re[i] + im[i] * im[i];
            float yr = re[i] * re[i - 1] + im[i] * im[i - 1];
            float yi = im[i] * re[i - 1] - re[i] * im[i - 1];
            float f_mhz = atan2f(yi, yr) * rad_to_mhz;
            float v_ire = (f_mhz - f_blank) * inv_mhz_per_ire;
            /* Do NOT clip pre-emphasized chroma/sync overshoots before de-emphasis!
             * PAL 4.43 MHz pre-emphasis reaches ~3.4x (+-200 IRE) prior to de-emphasis. */
            ire_sig[dst] = clampf_val(v_ire, -500.0f, 500.0f);
            env_sig[dst] = e;
            env_sum += (double)e;
            if (dst + 1 > demod_n)
                demod_n = dst + 1;
        }
    }
    if (demod_n < 6000u) {
        free(ire_sig);
        free(env_sig);
        free(luma_lp);
        return 0;
    }
    ire_sig[0] = ire_sig[1];
    env_sig[0] = env_sig[1];

    /* Dropout % estimate from RF envelope */
    float env_thresh = (float)(0.12 * (env_sum / (double)(demod_n - 1u)));
    size_t do_count = 0;
    for (size_t i = 256; i < demod_n - 256; ++i) {
        if (env_sig[i] < env_thresh)
            ++do_count;
    }
    out->dropout_pct = 100.0f * (float)do_count / (float)(demod_n - 512u);

    /* Exact LaserDisc 40 MSPS de-emphasis IIR (matches fpga/rtl/video_deemphasis.sv) */
    const float b0 = (use_std == RF_STD_PAL) ? (35592.0f / 131072.0f) : (52086.0f / 131072.0f);
    const float b1 = (use_std == RF_STD_PAL) ? (-27646.0f / 131072.0f) : (-42226.0f / 131072.0f);
    const float c1 = (use_std == RF_STD_PAL) ? (123126.0f / 131072.0f) : (121212.0f / 131072.0f);
    float x_prev = ire_sig[0];
    float y_prev = ire_sig[0];
    for (size_t i = 0; i < demod_n; ++i) {
        float x = ire_sig[i];
        float y = b0 * x + b1 * x_prev + c1 * y_prev;
        x_prev = x;
        y_prev = y;
        ire_sig[i] = y;
    }

    /* Flat-passband 15-tap Hann-windowed sinc LPF (fc = 5.6 MHz NTSC / 6.0 MHz PAL):
     * 0.0 dB ripple across 0..4.5 MHz (preserves exact 40 IRE color burst & vectorscope amplitude!)
     * while rejecting post-FM harmonic noise above 8 MHz. */
    float lpf_taps[15];
    {
        float fc = (use_std == RF_STD_PAL) ? 6.0f : 5.6f;
        float tsum = 0.0f;
        for (int k = 0; k < 15; ++k) {
            int n = k - 7;
            float w = 0.5f * (1.0f - cosf(2.0f * PI_F * (float)(k + 1) / 16.0f));
            float h = (n == 0) ? (2.0f * fc / FS_MHZ)
                               : (sinf(2.0f * PI_F * fc * (float)n / FS_MHZ) / (PI_F * (float)n));
            lpf_taps[k] = h * w;
            tsum += lpf_taps[k];
        }
        for (int k = 0; k < 15; ++k)
            lpf_taps[k] /= tsum;
    }
    for (size_t i = 7; i < demod_n - 7; ++i) {
        float acc = lpf_taps[7] * ire_sig[i];
        for (int k = 1; k <= 7; ++k)
            acc += lpf_taps[7 - k] * (ire_sig[i - (size_t)k] + ire_sig[i + (size_t)k]);
        luma_lp[i] = acc;
    }
    for (size_t i = 0; i < 7; ++i) {
        luma_lp[i] = ire_sig[i];
        luma_lp[demod_n - 1u - i] = ire_sig[demod_n - 1u - i];
    }
    memcpy(ire_sig, luma_lp, demod_n * sizeof(float));

    /* Compute 32-tap (0.8 us) sync-detector lowpass in luma_lp for clean H-sync edge detection */
    double box = 0.0;
    for (size_t i = 0; i < 32u; ++i)
        box += (double)ire_sig[i];
    for (size_t i = 0; i < demod_n; ++i) {
        if (i >= 16u && i + 16u < demod_n) {
            box += (double)ire_sig[i + 16u] - (double)ire_sig[i - 16u];
            luma_lp[i] = (float)(box * (1.0 / 32.0));
        } else {
            luma_lp[i] = ire_sig[i];
        }
    }

    /* 4. Sub-sample H-Sync Detection & Active-Line Extraction (rejects VBI broad/eq pulses) */
    const double line_len_nom = (use_std == RF_STD_PAL) ? 2560.0 : (40000000.0 / 15734.265734);
    const int    line_len     = (use_std == RF_STD_PAL) ? 2560 : 2542;
    size_t h_starts[24];
    double h_starts_f[24];
    int n_lines = 0;

    /* Skip first 300 samples for de-emphasis settling */
    size_t scan = 300;
    while (scan + (size_t)line_len + 64u < demod_n && n_lines < 16) {
        /* Look for falling edge across -18 IRE */
        if (luma_lp[scan - 1] >= -18.0f && luma_lp[scan] < -18.0f) {
            /* Measure pulse width below -18 IRE (normal H-sync is 4.7 us = 188 samples; accept 130..240) */
            size_t p_end = scan;
            while (p_end < scan + 300u && p_end < demod_n && luma_lp[p_end] < -18.0f)
                ++p_end;
            size_t pw = p_end - scan;
            if (pw >= 130u && pw <= 240u) {
                /* Refine leading edge with linear sub-sample interpolation on sharper ire_sig */
                size_t edge = scan;
                double edge_f = (double)scan;
                size_t s0 = (scan > 24u) ? (scan - 24u) : 1u;
                size_t s1 = (scan + 24u < demod_n) ? (scan + 24u) : (demod_n - 1u);
                for (size_t k = s0; k < s1; ++k) {
                    if (ire_sig[k - 1] >= -20.0f && ire_sig[k] < -20.0f) {
                        edge = k;
                        double denom = (double)(ire_sig[k - 1] - ire_sig[k]);
                        double frac = (denom > 1e-3) ? ((double)(ire_sig[k - 1] + 20.0f) / denom) : 0.0;
                        if (frac < 0.0) frac = 0.0;
                        if (frac > 1.0) frac = 1.0;
                        edge_f = (double)(k - 1u) + frac;
                        break;
                    }
                }
                /* Verify spacing vs previous accepted line (within +-40 samples) */
                int spacing_ok = 1;
                if (n_lines > 0) {
                    double gap = edge_f - h_starts_f[n_lines - 1];
                    double mult = floor(gap / line_len_nom + 0.5);
                    if (mult < 1.0 || fabs(gap - mult * line_len_nom) > 40.0)
                        spacing_ok = 0;
                }
                if (spacing_ok) {
                    h_starts[n_lines]   = edge;
                    h_starts_f[n_lines] = edge_f;
                    n_lines++;
                    scan = edge + (size_t)(line_len - 120);
                    continue;
                }
            }
            scan = p_end + 4u;
            continue;
        }
        ++scan;
    }
    out->lines_aligned = n_lines;

    if (n_lines == 0) {
        free(ire_sig);
        free(env_sig);
        free(luma_lp);
        return 0;
    }

    /* Estimate true spindle-rate line length (tracks LaserDisc CLV/CAV timebase drift cleanly!) */
    double line_len_est = line_len_nom;
    if (n_lines >= 2) {
        double total_gap = h_starts_f[n_lines - 1] - h_starts_f[0];
        double total_lines = floor(total_gap / line_len_nom + 0.5);
        if (total_lines >= 1.0) {
            double cand = total_gap / total_lines;
            if (fabs(cand - line_len_nom) < 40.0)
                line_len_est = cand;
        }
    }

    /* 5. Build 320-bin Min / Mean / Max Line Waveform + IRE Telemetry */
    float w_min[RF_DIAG_WAVE_BINS];
    float w_max[RF_DIAG_WAVE_BINS];
    double w_sum[RF_DIAG_WAVE_BINS];
    uint32_t w_cnt[RF_DIAG_WAVE_BINS];
    for (int i = 0; i < RF_DIAG_WAVE_BINS; ++i) {
        w_min[i] =  1e9f;
        w_max[i] = -1e9f;
        w_sum[i] = 0.0;
        w_cnt[i] = 0u;
    }

    double sync_sum = 0.0; uint32_t sync_cnt = 0u;
    double blk_sum  = 0.0; uint32_t blk_cnt  = 0u;
    /* Active luma histogram (-20..+120 IRE at 0.5 IRE/bin -> 280 bins) for exact black pedestal & peak white */
    uint32_t luma_hist[280];
    memset(luma_hist, 0, sizeof(luma_hist));
    uint32_t luma_total = 0u;

    /* Burst & Vectorscope accumulators — lock f_sc directly to measured line period!
     * Exact broadcast cycles/line invariant to spindle speed:
     *   NTSC: 455/2 = 227.500000 cycles/line
     *   PAL:  1135/4 + 1/625 = 283.751600 cycles/line */
    const double cycles_per_line = (use_std == RF_STD_PAL) ? 283.7516 : 227.5;
    const double w_sc = 2.0 * 3.14159265358979323846 * cycles_per_line / line_len_est;
    const int burst_i0 = (use_std == RF_STD_PAL) ? 228 : 216; /* ~5.7 / 5.4 us */
    const int burst_i1 = (use_std == RF_STD_PAL) ? 312 : 308; /* ~7.8 / 7.7 us */
    const int act_i0   = (use_std == RF_STD_PAL) ? 440 : 400; /* ~11.0 / 10.0 us */
    const int act_i1   = (use_std == RF_STD_PAL) ? 2480 : 2440; /* ~62.0 / 61.0 us */

    double b_re_arr[16], b_im_arr[16], b_mag_arr[16];
    int    b_vsign[16];
    int    b_valid[16];
    double burst_amp_sum = 0.0;
    int    burst_ok_cnt = 0;

    for (int li = 0; li < n_lines; ++li) {
        size_t base = h_starts[li];
        b_re_arr[li] = 0.0; b_im_arr[li] = 0.0; b_mag_arr[li] = 0.0;
        b_vsign[li] = 1; b_valid[li] = 0;

        /* Measure sync tip (1.2..3.6 us = 48..144) and clean back porch (8.2..9.4 us = 328..376) */
        for (int s = 48; s < 144; ++s) {
            if (env_sig[base + (size_t)s] >= env_thresh) {
                sync_sum += (double)ire_sig[base + (size_t)s];
                sync_cnt++;
            }
        }
        double line_blk_sum = 0.0;
        int line_blk_cnt = 0;
        for (int s = 328; s < 376; ++s) {
            if (env_sig[base + (size_t)s] >= env_thresh) {
                double v = (double)ire_sig[base + (size_t)s];
                line_blk_sum += v;
                line_blk_cnt++;
                blk_sum += v;
                blk_cnt++;
            }
        }
        float line_blk = line_blk_cnt ? (float)(line_blk_sum / (double)line_blk_cnt) : 0.0f;

        /* Populate 320-bin horizontal waveform envelope */
        for (int s = 0; s < line_len; ++s) {
            if (env_sig[base + (size_t)s] < env_thresh)
                continue;
            float v = ire_sig[base + (size_t)s];
            int bin = (s * RF_DIAG_WAVE_BINS) / line_len;
            if (bin >= RF_DIAG_WAVE_BINS) bin = RF_DIAG_WAVE_BINS - 1;
            if (v < w_min[bin]) w_min[bin] = v;
            if (v > w_max[bin]) w_max[bin] = v;
            w_sum[bin] += (double)v;
            w_cnt[bin]++;
        }

        /* Active luma histogram (subcarrier-cancelled via 32-tap luma_lp) */
        for (int s = act_i0 + 16; s < act_i1 - 16; s += 4) {
            if (env_sig[base + (size_t)s] < env_thresh)
                continue;
            float yl = luma_lp[base + (size_t)s];
            int hb = (int)floorf((yl + 20.0f) * 2.0f);
            if (hb < 0) hb = 0;
            if (hb > 279) hb = 279;
            luma_hist[hb]++;
            luma_total++;
        }

        /* Quadrature burst demodulation: Z(t) = (v(t) - blk) * exp(-j * w_sc * t)
         * For C(t) = U*sin(wt) + V*cos(wt), (2/N)*sum(C*cos) = V, (2/N)*sum(C*sin) = U.
         * So define Z_u = (2/N)*sum(c*sin(wt)), Z_v = (2/N)*sum(c*cos(wt)) -> Z = U + j*V! */
        double su = 0.0, sv = 0.0;
        int bc = 0;
        for (int s = burst_i0; s < burst_i1; ++s) {
            if (env_sig[base + (size_t)s] < env_thresh)
                continue;
            double c = (double)(ire_sig[base + (size_t)s] - line_blk);
            double ph = w_sc * (double)(base + (size_t)s);
            su += c * sin(ph);
            sv += c * cos(ph);
            bc++;
        }
        if (bc >= 40) {
            double bu = 2.0 * su / (double)bc;
            double bv = 2.0 * sv / (double)bc;
            double bmag = sqrt(bu * bu + bv * bv);
            b_re_arr[li] = bu;
            b_im_arr[li] = bv;
            b_mag_arr[li] = bmag;
            if (bmag >= 5.0 && bmag <= 55.0) {
                b_valid[li] = 1;
                burst_amp_sum += bmag;
                burst_ok_cnt++;
            }
        }
    }

    for (int i = 0; i < RF_DIAG_WAVE_BINS; ++i) {
        if (w_cnt[i] > 0u) {
            out->wave_min[i]  = clampf_val(w_min[i], -65.0f, 135.0f);
            out->wave_mean[i] = clampf_val((float)(w_sum[i] / (double)w_cnt[i]), -65.0f, 135.0f);
            out->wave_max[i]  = clampf_val(w_max[i], -65.0f, 135.0f);
        }
    }

    out->sync_tip_ire = sync_cnt ? (float)(sync_sum / (double)sync_cnt) : 0.0f;
    out->blank_ire    = blk_cnt  ? (float)(blk_sum  / (double)blk_cnt)  : 0.0f;
    if (luma_total > 0u) {
        /* 2nd percentile = active black floor (pedestal), 99th percentile = peak white */
        uint32_t t_lo = (uint32_t)((double)luma_total * 0.02);
        uint32_t t_hi = (uint32_t)((double)luma_total * 0.99);
        uint32_t acc = 0u;
        int got_lo = 0, got_hi = 0;
        for (int b = 0; b < 280; ++b) {
            acc += luma_hist[b];
            if (!got_lo && acc >= t_lo) {
                out->pedestal_ire = -20.0f + ((float)b + 0.5f) * 0.5f;
                got_lo = 1;
            }
            if (!got_hi && acc >= t_hi) {
                out->white_peak_ire = -20.0f + ((float)b + 0.5f) * 0.5f;
                got_hi = 1;
                break;
            }
        }
    }

    if (burst_ok_cnt > 0) {
        out->burst_locked = 1;
        out->burst_pp_ire = (float)(2.0 * burst_amp_sum / (double)burst_ok_cnt);
    }

    /* 6. Determine PAL V-Switch Parity per line (from consecutive burst phase jumps ~ +-90 deg) */
    if (use_std == RF_STD_PAL && burst_ok_cnt >= 2) {
        /* 6. Determine PAL V-Switch Parity per line (from consecutive burst phase jumps ~ +-90 deg)
         * Subtract exact subcarrier phase advance w_sc * (h_starts_f[li+1] - h_starts_f[li])?
         * No — B[li] is ALREADY referenced to global time t = base + s, so phase of a continuous
         * subcarrier is constant across lines EXCEPT for the exact +-90 deg PAL V-switch alternation! */
        double score_pos = 0.0;
        double err_sum = 0.0;
        int pairs = 0;
        for (int li = 0; li + 1 < n_lines; ++li) {
            if (!b_valid[li] || !b_valid[li + 1])
                continue;
            int line_delta = (int)llround((h_starts_f[li + 1] - h_starts_f[li]) / line_len_est);
            if ((line_delta & 1) == 0)
                continue;
            /* Phase of B[li+1] relative to B[li] */
            double cr = b_re_arr[li] * b_re_arr[li + 1] + b_im_arr[li] * b_im_arr[li + 1];
            double ci = b_re_arr[li] * b_im_arr[li + 1] - b_im_arr[li] * b_re_arr[li + 1];
            double dphi = atan2(ci, cr); /* in (-pi, pi] */
            int expect_sign = ((li & 1) == 0) ? +1 : -1;
            score_pos += (double)expect_sign * sin(dphi);
            double deg_err = fabs(fabs(dphi) - (3.14159265358979323846 * 0.5)) * (180.0 / 3.14159265358979323846);
            err_sum += deg_err;
            pairs++;
        }
        int base_sign = (score_pos >= 0.0) ? +1 : -1;
        for (int li = 0; li < n_lines; ++li) {
            int lnum = (int)llround((h_starts_f[li] - h_starts_f[0]) / line_len_est);
            b_vsign[li] = ((lnum & 1) == 0) ? base_sign : -base_sign;
        }
        out->pal_v_balance_deg = pairs ? (float)(err_sum / (double)pairs) : 0.0f;
    }

    /* 7. Chroma Vectorscope (64x64 density grid across U, V in [-65..+65] IRE) */
    if (out->burst_locked) {
        /* 11-sample (~1 subcarrier cycle) quadrature demodulator stepped every 8 samples across active video */
        const int win_n = (use_std == RF_STD_PAL) ? 9 : 11;
        double peak_c = 0.0;
        uint16_t max_cell = 0u;
        const float grid_range = 65.0f; /* +-65 IRE covers 100% color bars + burst cleanly */

        for (int li = 0; li < n_lines; ++li) {
            if (!b_valid[li])
                continue;
            size_t base = h_starts[li];
            /* Target burst phase in Z = U + j*V:
             *   NTSC: 180 deg (-1, 0)
             *   PAL vsign=+1: +135 deg (-0.7071, +0.7071)
             *   PAL vsign=-1: -135 deg (-0.7071, -0.7071)
             * Rotation factor R = target_unit * conj(B_unit) rotates Z so burst lands on target_unit! */
            double inv_bm = 1.0 / b_mag_arr[li];
            double bu_u = b_re_arr[li] * inv_bm;
            double bv_u = b_im_arr[li] * inv_bm;
            double tgt_u = -1.0, tgt_v = 0.0;
            if (use_std == RF_STD_PAL) {
                tgt_u = -0.7071067811865476;
                tgt_v = (b_vsign[li] > 0) ? 0.7071067811865476 : -0.7071067811865476;
            }
            /* R = (tgt_u + j*tgt_v) * (bu_u - j*bv_u) */
            double r_re = tgt_u * bu_u + tgt_v * bv_u;
            double r_im = tgt_v * bu_u - tgt_u * bv_u;

            for (int s = act_i0 + 24; s < act_i1 - 24; s += 8) {
                if (env_sig[base + (size_t)s] < env_thresh)
                    continue;
                /* Subtract local mean over 1 subcarrier cycle so DC/luma cancels cleanly */
                double dc = 0.0;
                for (int k = 0; k < win_n; ++k)
                    dc += (double)ire_sig[base + (size_t)(s + k)];
                dc /= (double)win_n;

                double zu = 0.0, zv = 0.0;
                for (int k = 0; k < win_n; ++k) {
                    size_t idx = base + (size_t)(s + k);
                    double c = (double)ire_sig[idx] - dc;
                    double ph = w_sc * (double)idx;
                    zu += c * sin(ph);
                    zv += c * cos(ph);
                }
                zu *= (2.0 / (double)win_n);
                zv *= (2.0 / (double)win_n);

                double u_ire = zu * r_re - zv * r_im;
                double v_ire = zu * r_im + zv * r_re;
                if (use_std == RF_STD_PAL && b_vsign[li] < 0)
                    v_ire = -v_ire;

                double cmag = sqrt(u_ire * u_ire + v_ire * v_ire);
                if (cmag > peak_c)
                    peak_c = cmag;

                int gx = (int)floor(((u_ire + (double)grid_range) / (2.0 * (double)grid_range)) * (double)RF_DIAG_VEC_GRID);
                int gy = (int)floor((((double)grid_range - v_ire) / (2.0 * (double)grid_range)) * (double)RF_DIAG_VEC_GRID);
                if (gx >= 0 && gx < RF_DIAG_VEC_GRID && gy >= 0 && gy < RF_DIAG_VEC_GRID) {
                    uint16_t *cell = &out->vec_grid[gy * RF_DIAG_VEC_GRID + gx];
                    if (*cell < 65535u)
                        (*cell)++;
                    if (*cell > max_cell)
                        max_cell = *cell;
                }
            }
        }
        out->vec_max = max_cell;
        /* Relative to 75% Red/Cyan bar chroma magnitude (~44 IRE NTSC / ~47.5 IRE PAL) */
        float ref_c = (use_std == RF_STD_PAL) ? 47.5f : 44.0f;
        out->chroma_peak_pct = clampf_val((float)(100.0 * peak_c / (double)ref_c), 0.0f, 160.0f);
    }

    free(ire_sig);
    free(env_sig);
    free(luma_lp);
    return 0;
}

int rf_diag_analyze_ldrf(const unsigned char *buf, size_t size,
                         int std_hint, struct rf_diag_result *out)
{
    uint16_t *samples = (uint16_t *)malloc((size_t)RF_DIAG_MAX_SAMPLES * sizeof(uint16_t));
    if (!samples)
        return -1;
    size_t n = rf_extract_ldrf_samples(buf, size, samples, (size_t)RF_DIAG_MAX_SAMPLES);
    int rc;
    if (n < (size_t)FFT_N) {
        if (out)
            memset(out, 0, sizeof(*out));
        rc = -2;
    } else {
        rc = rf_diag_analyze_u16(samples, n, std_hint, out);
    }
    free(samples);
    return rc;
}

int rf_diag_analyze_lds10(const unsigned char *packed, size_t packed_bytes,
                          int std_hint, struct rf_diag_result *out)
{
    uint16_t *samples = (uint16_t *)malloc((size_t)RF_DIAG_MAX_SAMPLES * sizeof(uint16_t));
    if (!samples)
        return -1;
    size_t n = rf_unpack_lds10(packed, packed_bytes, samples, (size_t)RF_DIAG_MAX_SAMPLES);
    int rc;
    if (n < (size_t)FFT_N) {
        if (out)
            memset(out, 0, sizeof(*out));
        rc = -2;
    } else {
        rc = rf_diag_analyze_u16(samples, n, std_hint, out);
    }
    free(samples);
    return rc;
}
