// Real-time LaserDisc AC-3 RF demodulator for the DE25 8.0 MSPS ASH1 stream.
//
// Pipeline:
//   8.0 MSPS real RF (from FPGA audio_fir_240)
//     -> exact 25-sample 2.88 MHz complex NCO mix (2.88 / 8.0 = 9 / 25)
//     -> 33-tap symmetric LPF decimate-by-4 -> 2.0 MSPS complex I/Q
//     -> 43-tap RRC matched filter (alpha = 0.7, +/-3 symbols at 6.9444 sps)
//     -> fractional-lag differential QPSK detector (lag = 125/18 = 6.9444 samples)
//     -> second-order symbol timing DPLL (288 ksym/s, fn = 1800 Hz, zeta = 0.6)
//     -> 160-symbol frame synchronizer (0 1 1 3 <0..71> 0 0 0 0 + 37 bytes)
//     -> 72-frame block deinterleaver + C1 RS(37,33) + C2 RS(36,32)
//     -> ATSC A/52 1536-byte 48 kHz 384 kbps AC-3 syncframe + dual CRC-16 check
#pragma once

#include "ac3_rs.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <complex>
#include <cstdint>
#include <functional>
#include <vector>
#ifdef __aarch64__
#include <arm_neon.h>
#endif

namespace ac3_rf {

// ATSC A/52 CRC-16 (poly x^16 + x^15 + x^2 + 1 = 0x8005, MSB-first, init 0).
inline uint16_t ac3_crc16(const uint8_t* data, size_t len, uint16_t crc = 0) {
    for (size_t i = 0; i < len; ++i) {
        crc ^= uint16_t(data[i]) << 8;
        for (int b = 0; b < 8; ++b) {
            crc = (crc & 0x8000u) ? uint16_t((crc << 1) ^ 0x8005u) : uint16_t(crc << 1);
        }
    }
    return crc;
}

// Validate a 1536-byte LaserDisc AC-3 syncframe (48 kHz, 384 kbps: fscod=0, frmsizecod=0x1C).
// Per ATSC A/52 Section 5.4.1:
//   - crc1 covers bytes [2 .. 2*floor(5*768/8) - 1] = [2 .. 959] (958 bytes, residue == 0)
//   - crc2 covers bytes [2 .. 1535] (1534 bytes, residue == 0)
inline bool validate_ac3_frame(const std::array<uint8_t, 1536>& f) {
    if (f[0] != 0x0Bu || f[1] != 0x77u || f[4] != 0x1Cu) return false;
    // 5/8 of 768 16-bit words = 480 words = 960 bytes -> bytes [2..959]
    if (ac3_crc16(f.data() + 2, 958) != 0) return false;
    if (ac3_crc16(f.data() + 2, 1534) != 0) return false;
    return true;
}

struct Ac3Frame {
    uint64_t rf_index = 0; // Approximate 40 MSPS RF sample index of frame start
    std::array<uint8_t, 1536> bytes{};
    bool crc_ok = false;
};

struct DemodStats {
    uint64_t input_samples_8m = 0;
    uint64_t symbols = 0;
    uint64_t frames_synced = 0;
    uint64_t blocks_completed = 0;
    uint64_t blocks_valid_header = 0;
    uint64_t ac3_frames_ok = 0;
    uint64_t ac3_frames_bad_crc = 0;
    RsStats c1;
    RsStats c2;
    float dqpsk_snr_db = 0.0f;
    bool qpsk_quadrant_balanced = false;
    bool locked = false;
};

class Ac3RfDemodulator {
public:
    static constexpr double kInputRate = 8000000.0;     // 40 MSPS / 5
    static constexpr double kCarrierHz = 2880000.0;     // Exact 9/25 of 8 MHz
    static constexpr int kDecim = 4;                    // 8.0 -> 2.0 MSPS
    static constexpr double kIqRate = kInputRate / kDecim;
    static constexpr double kSymbolRate = 288000.0;
    static constexpr double kSps = kIqRate / kSymbolRate; // 125 / 18 = 6.944444...
    static constexpr double kRrcAlpha = 0.7;

    static constexpr int kLpfTaps = 65;
    static constexpr int kRrcTaps = 43; // +/-3 symbols at 6.944 sps (~20.8 -> 21 half-span)
    static constexpr int kMixPeriod = 25;

    using FrameCallback = std::function<void(const Ac3Frame&)>;

    explicit Ac3RfDemodulator(FrameCallback cb = nullptr) : callback_(std::move(cb)) {
        init_tables();
        reset();
    }

    void set_callback(FrameCallback cb) { callback_ = std::move(cb); }

    void reset() {
        stats_ = DemodStats{};
        mix_phase_ = 0;
        decim_phase_ = 0;
        blk_i_.fill(0.0f);
        blk_q_.fill(0.0f);
        rrc_head_ = 0;
        rrc_i_.fill(0.0f);
        rrc_q_.fill(0.0f);
        lag_head_ = 0;
        lag_i_.fill(0.0f);
        lag_q_.fill(0.0f);

        // Second-order symbol timing DPLL (phase counter in [0, 1))
        dpll_phase_ = 0.0;
        dpll_freq_ = kSymbolRate / kIqRate;
        prev_raw_sym_ = 0;
        trans_count_ = 0;
        trans_phase_ = 0.0;
        snr_sig_ = 0.0f;
        snr_err_ = 0.0f;
        quad_hist_.fill(0);
        quad_window_count_ = 0;
        erased_consec_ = 0;
        syms_since_ac3_ok_ = 0;

        // Frame synchronizer state
        sync_matched_ = 0;
        sync_lock_score_ = 0;
        in_payload_ = false;
        payload_sym_idx_ = 0;
        cur_frame_no_ = 0;
        prev_frame_no_ = 71;
        total_syms_ = 0;

        // Block assembler & AC-3 extractor state
        expected_seq_ = 0;
        consec_seq_ = 0;
        ac3_idx_ = 0;
        have_block_rf_ = false;
        block_start_rf_ = 0;
        cur_ac3_rf_ = 0;
    }

    // Push a block of 8.0 MSPS real samples (e.g. from FPGA ASH1 stream).
    // base_rf_index is the 40 MSPS RF index of samples[0].
    void process_8m(const float* samples, size_t count, uint64_t base_rf_index = 0) {
        size_t pos = 0;
        while (pos < count) {
            const size_t chunk = std::min<size_t>(kMixChunk, count - pos);
            stats_.input_samples_8m += chunk;

            // Branchless-inner-loop 2.88 MHz complex mix into L1-resident overlap buffer
            size_t m = 0;
            while (m < chunk) {
                const size_t run = std::min<size_t>(chunk - m, size_t(kMixPeriod - mix_phase_));
                const float* src = samples + pos + m;
                const float* cl = cos_lut_.data() + mix_phase_;
                const float* sl = sin_lut_.data() + mix_phase_;
                float* di = blk_i_.data() + (kLpfTaps - 1) + m;
                float* dq = blk_q_.data() + (kLpfTaps - 1) + m;
                for (size_t j = 0; j < run; ++j) {
                    float x = src[j];
                    di[j] = x * cl[j];
                    dq[j] = x * sl[j];
                }
                mix_phase_ += int(run);
                if (mix_phase_ == kMixPeriod) mix_phase_ = 0;
                m += run;
            }

            // Decimate-by-4 65-tap NEON FIR directly over contiguous overlap buffer
            size_t first = size_t(kDecim - 1 - decim_phase_);
            size_t idx = first;
            for (; idx < chunk; idx += kDecim) {
                float si, sq;
                fir_iq(blk_i_.data() + idx, blk_q_.data() + idx, lpf_k_.data(), kLpfTaps, si, sq);
                push_2m_iq(si, sq, base_rf_index + (pos + idx) * 5ULL);
            }
            decim_phase_ = int((size_t(decim_phase_) + chunk) % kDecim);

            // Shift last (kLpfTaps - 1) mixed samples into history prefix
            std::memmove(blk_i_.data(), blk_i_.data() + chunk, (kLpfTaps - 1) * sizeof(float));
            std::memmove(blk_q_.data(), blk_q_.data() + chunk, (kLpfTaps - 1) * sizeof(float));
            pos += chunk;
        }
    }

    void process_8m_i32(const int32_t* samples, size_t count, uint64_t base_rf_index = 0) {
        std::array<float, kMixChunk> tmp{};
        size_t pos = 0;
        while (pos < count) {
            size_t chunk = std::min<size_t>(kMixChunk, count - pos);
            for (size_t i = 0; i < chunk; ++i) tmp[i] = float(samples[pos + i]);
            process_8m(tmp.data(), chunk, base_rf_index + pos * 5ULL);
            pos += chunk;
        }
    }

    const DemodStats& stats() const { return stats_; }

    float dqpsk_snr_db() const {
        return (snr_err_ > 1e-12f) ? (20.0f * std::log10(snr_sig_ / snr_err_)) : 0.0f;
    }

    // Push raw symbols directly (exposed for deterministic framing/RS unit tests).
    void push_symbol(uint8_t sym, uint64_t rf_index, bool rf_erased = false) {
        ++stats_.symbols;
        ++total_syms_;
        if (syms_since_ac3_ok_ < 288000u) ++syms_since_ac3_ok_;
        handle_symbol(sym & 3u, rf_index, rf_erased);
        if (syms_since_ac3_ok_ >= 144000u || (sync_lock_score_ == 0 && syms_since_ac3_ok_ >= 57600u)) {
            stats_.locked = false;
        }
    }

private:
    static constexpr double kPi = 3.14159265358979323846;

    std::array<float, kMixPeriod> cos_lut_{};
    std::array<float, kMixPeriod> sin_lut_{};
    std::array<float, kLpfTaps> lpf_k_{};
    std::array<float, kRrcTaps> rrc_k_{};

    // DPLL loop filter gains (natural freq 1800 Hz, damping 0.6 at symbol rate)
    double dpll_kp_ = 0.0;
    double dpll_ki_ = 0.0;
    double dpll_fmin_ = 0.0;
    double dpll_fmax_ = 0.0;

    FrameCallback callback_;
    DemodStats stats_{};

    static constexpr size_t kMixChunk = 1024;
    int mix_phase_ = 0;
    int decim_phase_ = 0;
    std::array<float, (kLpfTaps - 1) + kMixChunk> blk_i_{};
    std::array<float, (kLpfTaps - 1) + kMixChunk> blk_q_{};

    int rrc_head_ = 0;
    std::array<float, kRrcTaps * 2> rrc_i_{};
    std::array<float, kRrcTaps * 2> rrc_q_{};

    static constexpr int kLagCap = 16;
    int lag_head_ = 0;
    std::array<float, kLagCap> lag_i_{};
    std::array<float, kLagCap> lag_q_{};

    double dpll_phase_ = 0.0;
    double dpll_freq_ = 0.0;
    uint8_t prev_raw_sym_ = 0;
    int trans_count_ = 0;
    double trans_phase_ = 0.0;
    float snr_sig_ = 0.0f;
    float snr_err_ = 0.0f;
    std::array<uint32_t, 4> quad_hist_{};
    uint32_t quad_window_count_ = 0;
    uint32_t erased_consec_ = 0;
    uint32_t syms_since_ac3_ok_ = 0;

    // Frame sync state: 12-symbol header = [0,1,1,3, n3,n2,n1,n0, 0,0,0,0] + 148 payload symbols
    int sync_matched_ = 0;
    int sync_lock_score_ = 0;
    bool in_payload_ = false;
    int payload_sym_idx_ = 0;
    uint8_t frame_no_syms_[4]{};
    int cur_frame_no_ = 0;
    int prev_frame_no_ = 71;
    std::array<uint8_t, 148> payload_syms_{};
    std::array<uint8_t, 148> payload_erased_{};
    uint64_t total_syms_ = 0;
    uint64_t frame_start_rf_ = 0;

    // 72-frame block assembly
    std::array<std::array<uint8_t, 37>, 72> raw_block_{};
    std::array<std::array<uint8_t, 37>, 72> raw_erased_{};
    int expected_seq_ = 0;
    int consec_seq_ = 0;
    bool have_block_rf_ = false;
    uint64_t block_start_rf_ = 0;

    // AC-3 syncframe assembly
    int ac3_idx_ = 0;
    uint64_t cur_ac3_rf_ = 0;
    std::array<uint8_t, 1536> ac3_buf_{};

    static double bessel_i0(double x) {
        double sum = 1.0, term = 1.0;
        double x2 = (x * x) * 0.25;
        for (int k = 1; k <= 25; ++k) {
            term *= x2 / (double(k) * double(k));
            sum += term;
            if (term < 1e-15 * sum) break;
        }
        return sum;
    }

    void init_tables() {
        // Exact 25-sample 2.88 MHz downconversion LO: exp(-j 2*pi * 9/25 * n)
        for (int n = 0; n < kMixPeriod; ++n) {
            double ang = -2.0 * kPi * (9.0 * n) / 25.0;
            cos_lut_[n] = float(std::cos(ang));
            sin_lut_[n] = float(std::sin(ang));
        }

        // 65-tap Kaiser-windowed LPF (beta=6.5, fc = 310 kHz at 8 MHz):
        // flat across +/-245 kHz AC-3 band, >65 dB rejection at -504 kHz (2.301 MHz FM L peak dev)
        // and at 2.0 MHz alias images.
        const int lpf_mid = kLpfTaps / 2;
        const double fc = 310000.0 / kInputRate;
        const double beta = 6.5;
        const double inv_i0 = 1.0 / bessel_i0(beta);
        double lpf_sum = 0.0;
        for (int i = 0; i < kLpfTaps; ++i) {
            double m = double(i - lpf_mid);
            double sinc = (m == 0.0) ? (2.0 * fc) : (std::sin(2.0 * kPi * fc * m) / (kPi * m));
            double r = m / double(lpf_mid);
            double win = bessel_i0(beta * std::sqrt(std::max(0.0, 1.0 - r * r))) * inv_i0;
            lpf_k_[i] = float(sinc * win);
            lpf_sum += lpf_k_[i];
        }
        for (float& c : lpf_k_) c = float(c / lpf_sum);

        // 43-tap Root-Raised-Cosine matched filter at 2.0 MSPS (sps = 125/18, alpha = 0.7)
        const int rrc_mid = kRrcTaps / 2;
        double rrc_energy = 0.0;
        for (int i = 0; i < kRrcTaps; ++i) {
            double t = double(i - rrc_mid) / kSps; // in symbol periods
            double h = 0.0;
            if (std::abs(t) < 1e-12) {
                h = 1.0 - kRrcAlpha + (4.0 * kRrcAlpha / kPi);
            } else if (std::abs(std::abs(4.0 * kRrcAlpha * t) - 1.0) < 1e-9) {
                double p = kPi / (4.0 * kRrcAlpha);
                h = (kRrcAlpha / std::sqrt(2.0)) *
                    ((1.0 + 2.0 / kPi) * std::sin(p) + (1.0 - 2.0 / kPi) * std::cos(p));
            } else {
                double num = std::sin(kPi * t * (1.0 - kRrcAlpha)) +
                             4.0 * kRrcAlpha * t * std::cos(kPi * t * (1.0 + kRrcAlpha));
                double den = kPi * t * (1.0 - std::pow(4.0 * kRrcAlpha * t, 2.0));
                h = num / den;
            }
            rrc_k_[i] = float(h);
            rrc_energy += h * h;
        }
        float rrc_norm = float(1.0 / std::sqrt(rrc_energy));
        for (float& c : rrc_k_) c *= rrc_norm;

        // Second-order DPLL gains: natural frequency 1800 Hz, damping 0.7.
        // Loop updates once per symbol: phase is in symbols, freq is in symbols/IQ-sample.
        const double wn = 2.0 * kPi * 1800.0 / kSymbolRate;
        const double zeta = 0.7;
        const double kd = 0.5;
        dpll_kp_ = (2.0 * zeta * wn) / kd;
        dpll_ki_ = (wn * wn) / (kd * kSps);
        // Allow +/-1.5% symbol-rate tracking for LaserDisc spindle variation
        const double f_nom = kSymbolRate / kIqRate;
        dpll_fmin_ = f_nom * 0.985;
        dpll_fmax_ = f_nom * 1.015;
    }

    static inline void fir_iq(const float* xi, const float* xq, const float* k, int n,
                              float& oi, float& oq) {
#ifdef __aarch64__
        float32x4_t ai0 = vdupq_n_f32(0.0f), ai1 = vdupq_n_f32(0.0f);
        float32x4_t aq0 = vdupq_n_f32(0.0f), aq1 = vdupq_n_f32(0.0f);
        int i = 0;
        for (; i + 8 <= n; i += 8) {
            float32x4_t c0 = vld1q_f32(k + i);
            float32x4_t c1 = vld1q_f32(k + i + 4);
            ai0 = vfmaq_f32(ai0, vld1q_f32(xi + i), c0);
            ai1 = vfmaq_f32(ai1, vld1q_f32(xi + i + 4), c1);
            aq0 = vfmaq_f32(aq0, vld1q_f32(xq + i), c0);
            aq1 = vfmaq_f32(aq1, vld1q_f32(xq + i + 4), c1);
        }
        for (; i + 4 <= n; i += 4) {
            float32x4_t c0 = vld1q_f32(k + i);
            ai0 = vfmaq_f32(ai0, vld1q_f32(xi + i), c0);
            aq0 = vfmaq_f32(aq0, vld1q_f32(xq + i), c0);
        }
        float si = vaddvq_f32(vaddq_f32(ai0, ai1));
        float sq = vaddvq_f32(vaddq_f32(aq0, aq1));
        for (; i < n; ++i) {
            si += xi[i] * k[i];
            sq += xq[i] * k[i];
        }
        oi = si;
        oq = sq;
#else
        float si = 0.0f, sq = 0.0f;
        for (int i = 0; i < n; ++i) {
            si += xi[i] * k[i];
            sq += xq[i] * k[i];
        }
        oi = si;
        oq = sq;
#endif
    }

    inline void push_2m_iq(float i_in, float q_in, uint64_t rf_index) {
        rrc_i_[rrc_head_] = rrc_i_[rrc_head_ + kRrcTaps] = i_in;
        rrc_q_[rrc_head_] = rrc_q_[rrc_head_ + kRrcTaps] = q_in;
        int end = rrc_head_ + kRrcTaps;
        if (++rrc_head_ == kRrcTaps) rrc_head_ = 0;

        float fi, fq;
        fir_iq(rrc_i_.data() + end - kRrcTaps + 1,
               rrc_q_.data() + end - kRrcTaps + 1,
               rrc_k_.data(), kRrcTaps, fi, fq);

        // Store in 1-symbol lag delay line (lag = 125/18 = 6 + 17/18 samples)
        lag_i_[lag_head_] = fi;
        lag_q_[lag_head_] = fq;
        int idx6 = (lag_head_ - 6) & (kLagCap - 1);
        int idx7 = (lag_head_ - 7) & (kLagCap - 1);
        lag_head_ = (lag_head_ + 1) & (kLagCap - 1);

        constexpr float w = 17.0f / 18.0f;
        float pi = lag_i_[idx6] + w * (lag_i_[idx7] - lag_i_[idx6]);
        float pq = lag_q_[idx6] + w * (lag_q_[idx7] - lag_q_[idx6]);

        // Differential product: z[n] * conj(z[n - Ts])
        float re = fi * pi + fq * pq;
        float im = fq * pi - fi * pq;

        // Quadrant decision (verified on real Pioneer/Dolby LaserDisc AC-3 RF):
        // 0 deg -> 0 (00), -90 deg -> 1 (01), +90 deg -> 2 (10), 180 deg -> 3 (11).
        uint8_t sym;
        float are = std::abs(re);
        float aim = std::abs(im);
        float major, minor;
        if (are >= aim) {
            sym = (re >= 0.0f) ? 0u : 3u;
            major = are;
            minor = aim;
        } else {
            sym = (im >= 0.0f) ? 2u : 1u;
            major = aim;
            minor = are;
        }

        // Advance symbol timing DPLL
        if (sym != prev_raw_sym_) {
            ++trans_count_;
            trans_phase_ = dpll_phase_;
            prev_raw_sym_ = sym;
        }

        dpll_phase_ += dpll_freq_;
        if (dpll_phase_ >= 1.0) {
            dpll_phase_ -= 1.0;
            // Detect RF dropout envelope collapse (>13 dB drop below tracked carrier).
            // Freeze DPLL & envelope reference during dropouts so phase/freq stay locked,
            // and propagate RF erasure flags to C1 so all-zero dropout blocks aren't
            // mistaken for valid zero RS codewords.
            bool rf_erased = (stats_.symbols > 64) && (snr_sig_ > 0.0f) && (major < 0.05f * snr_sig_);
            if (rf_erased) {
                if (erased_consec_ < 14400u) {
                    ++erased_consec_;
                } else {
                    // Sustained >50 ms RF drop/disc swap: release stale AGC reference so quieter discs lock.
                    snr_sig_ = major;
                    snr_err_ = minor;
                    erased_consec_ = 0;
                    rf_erased = false;
                }
            } else {
                erased_consec_ = 0;
            }
            // Ideal transition is at phase = 0.5 (midpoint between sampling instants).
            if (!rf_erased && trans_count_ == 1) {
                double err = 0.5 - trans_phase_;
                dpll_freq_ = std::clamp(dpll_freq_ + dpll_ki_ * err, dpll_fmin_, dpll_fmax_);
                dpll_phase_ = std::clamp(dpll_phase_ + dpll_kp_ * err, 0.0, 0.99);
            }
            trans_count_ = 0;

            if (!rf_erased) {
                // Track exponential DQPSK decision SNR and 1024-symbol 4-quadrant balance.
                // True 2.88 MHz QPSK visits all 4 symbols roughly equally (~256 each per 1024),
                // whereas a 2.8125 MHz Right Analog FM carrier (-67.5 kHz -> -84.4 deg/sym) stays
                // pinned in sym==1 and fails the 4-quadrant balance gate.
                snr_sig_ = (stats_.symbols < 16) ? major : (0.995f * snr_sig_ + 0.005f * major);
                snr_err_ = (stats_.symbols < 16) ? minor : (0.995f * snr_err_ + 0.005f * minor);
                ++quad_hist_[sym & 3u];
                if (++quad_window_count_ >= 1024u) {
                    if (snr_err_ > 1e-12f) {
                        stats_.dqpsk_snr_db = 20.0f * std::log10(snr_sig_ / snr_err_);
                    }
                    uint32_t active_quads = 0;
                    for (uint32_t c : quad_hist_) {
                        if (c >= 6u) ++active_quads;
                    }
                    const uint32_t min_q = std::min({quad_hist_[0], quad_hist_[1], quad_hist_[2], quad_hist_[3]});
                    // Real 2.88 MHz AC-3 QPSK visits all 4 quadrants in every 1024-symbol window
                    // (even during all-zero silent padding blocks via [0,1,1,3,fn] sync headers),
                    // whereas a 2.8125 MHz Right Analog FM carrier never reaches the +90 deg quadrant.
                    stats_.qpsk_quadrant_balanced = (min_q >= 1u) && (active_quads >= 3u);
                    quad_hist_.fill(0);
                    quad_window_count_ = 0;
                }
            }
            push_symbol(sym, rf_index, rf_erased);
        }
    }

    void handle_symbol(uint8_t s, uint64_t rf_index, bool rf_erased) {
        if (in_payload_) {
            if (payload_sym_idx_ < 0) {
                ++payload_sym_idx_;
                return;
            }
            payload_syms_[payload_sym_idx_] = s;
            payload_erased_[payload_sym_idx_] = rf_erased ? 1u : 0u;
            ++payload_sym_idx_;
            if (payload_sym_idx_ == 148) {
                std::array<uint8_t, 37> frame{};
                std::array<uint8_t, 37> erased{};
                for (int j = 0; j < 37; ++j) {
                    frame[j] = uint8_t((payload_syms_[j * 4 + 0] << 6) |
                                       (payload_syms_[j * 4 + 1] << 4) |
                                       (payload_syms_[j * 4 + 2] << 2) |
                                       (payload_syms_[j * 4 + 3]));
                    erased[j] = uint8_t(payload_erased_[j * 4 + 0] | payload_erased_[j * 4 + 1] |
                                        payload_erased_[j * 4 + 2] | payload_erased_[j * 4 + 3]);
                }
                ++stats_.frames_synced;
                handle_frame(cur_frame_no_, frame, erased, frame_start_rf_);
                prev_frame_no_ = cur_frame_no_;
                in_payload_ = false;
                payload_sym_idx_ = 0;
                sync_matched_ = 0;
            }
            return;
        }

        // Match 12-symbol sync header: [0, 1, 1, 3, n3, n2, n1, n0, 0, 0, 0, 0]
        bool ok = false;
        if (!rf_erased) {
            switch (sync_matched_) {
                case 0: ok = (s == 0); break;
                case 1: ok = (s == 1); break;
                case 2: ok = (s == 1); break;
                case 3: ok = (s == 3); break;
                case 4: case 5: case 6: case 7:
                    frame_no_syms_[sync_matched_ - 4] = s;
                    ok = true;
                    break;
                case 8: case 9: case 10: case 11:
                    ok = (s == 0);
                    break;
                default: ok = false; break;
            }
        }

        if (ok) {
            if (sync_matched_ == 0) frame_start_rf_ = rf_index;
            ++sync_matched_;
            if (sync_matched_ == 12) {
                int fn = (frame_no_syms_[0] << 6) | (frame_no_syms_[1] << 4) |
                         (frame_no_syms_[2] << 2) | frame_no_syms_[3];
                if (fn < 72) {
                    cur_frame_no_ = fn;
                    sync_lock_score_ = std::min(sync_lock_score_ + 1, 12);
                    in_payload_ = true;
                    payload_sym_idx_ = 0;
                } else if (sync_lock_score_ > 0) {
                    // Flywheel across corrupted frame number during a dropout
                    --sync_lock_score_;
                    cur_frame_no_ = (prev_frame_no_ + 1) % 72;
                    in_payload_ = true;
                    payload_sym_idx_ = 0;
                } else {
                    sync_matched_ = 0;
                }
            }
        } else if (sync_lock_score_ > 0) {
            // Flywheel through damaged sync header while locked: consume remaining
            // header symbols cleanly so frame alignment stays intact for C1/C2 FEC.
            --sync_lock_score_;
            int rem_hdr = 12 - sync_matched_ - 1;
            // Enter flywheel header skip using negative payload_sym_idx_
            cur_frame_no_ = (prev_frame_no_ + 1) % 72;
            in_payload_ = true;
            payload_sym_idx_ = -rem_hdr;
            // Handle case where mismatch happened on symbol 11 (rem_hdr == 0)
            if (payload_sym_idx_ < 0) {
                // We will absorb |payload_sym_idx_| header symbols before payload[0]
            }
        } else {
            // Re-check if current symbol starts a fresh header (s == 0)
            sync_matched_ = (s == 0) ? 1 : 0;
            if (sync_matched_ == 1) frame_start_rf_ = rf_index;
        }
    }

    // Override handle_symbol payload branch for negative flywheel skip:
    void handle_frame(int frame_no, const std::array<uint8_t, 37>& data,
                      const std::array<uint8_t, 37>& erased, uint64_t rf_index) {
        int used_no = frame_no;
        if (frame_no != expected_seq_) {
            if (consec_seq_ < 3) {
                if (frame_no == 0) {
                    expected_seq_ = 0;
                    used_no = 0;
                    consec_seq_ = 1;
                } else {
                    expected_seq_ = 0;
                    consec_seq_ = 0;
                    return;
                }
            } else {
                // Flywheel one missing/corrupted frame number inside a locked block
                used_no = expected_seq_;
                consec_seq_ = 0;
            }
        } else {
            ++consec_seq_;
        }

        if (used_no == 0) {
            block_start_rf_ = rf_index;
            have_block_rf_ = true;
        }
        raw_block_[used_no] = data;
        raw_erased_[used_no] = erased;

        if (used_no == 71) {
            expected_seq_ = 0;
            ++stats_.blocks_completed;
            if (snr_err_ > 1e-12f) {
                stats_.dqpsk_snr_db = 20.0f * std::log10(snr_sig_ / snr_err_);
            }
            decode_block();
        } else {
            expected_seq_ = used_no + 1;
        }
    }

    void decode_block() {
        // Step 1: C1 RS(37, 33) on 36 double-frames (2 interleaved codewords per row)
        std::array<uint8_t, 36 * 66> c1_bytes{};
        std::array<uint8_t, 36 * 66> c1_erased{};
        std::array<uint8_t, 37> cw1{}, cw2{};

        for (int row = 0; row < 36; ++row) {
            int rf_e1 = 0, rf_e2 = 0;
            for (int i = 0; i < 37; ++i) {
                int i1 = i * 2;
                int i2 = i * 2 + 1;
                cw1[i] = raw_block_[row * 2 + i1 / 37][i1 % 37];
                cw2[i] = raw_block_[row * 2 + i2 / 37][i2 % 37];
                rf_e1 += raw_erased_[row * 2 + i1 / 37][i1 % 37];
                rf_e2 += raw_erased_[row * 2 + i2 / 37][i2 % 37];
            }
            bool e1 = false, e2 = false;
            if (rf_e1 >= 2) {
                e1 = true;
                ++stats_.c1.words;
                ++stats_.c1.uncorrectable;
            } else {
                RsC1::decode_c1(cw1.data(), &e1, &stats_.c1);
            }
            if (rf_e2 >= 2) {
                e2 = true;
                ++stats_.c1.words;
                ++stats_.c1.uncorrectable;
            } else {
                RsC1::decode_c1(cw2.data(), &e2, &stats_.c1);
            }
            for (int i = 0; i < 33; ++i) {
                c1_bytes[row * 66 + i * 2] = cw1[i];
                c1_bytes[row * 66 + i * 2 + 1] = cw2[i];
                c1_erased[row * 66 + i * 2] = e1 ? 1u : 0u;
                c1_erased[row * 66 + i * 2 + 1] = e2 ? 1u : 0u;
            }
        }

        // Step 2: C2 RS(36, 32) on 66 columns
        std::array<std::array<uint8_t, 32>, 66> c2_out{};
        std::array<uint8_t, 36> col_data{};
        std::array<uint8_t, 36> col_eras{};
        for (int col = 0; col < 66; ++col) {
            for (int row = 0; row < 36; ++row) {
                col_data[row] = c1_bytes[row * 66 + col];
                col_eras[row] = c1_erased[row * 66 + col];
            }
            RsC2::decode_c2(col_data.data(), col_eras.data(), &stats_.c2);
            for (int row = 0; row < 32; ++row) {
                c2_out[col][row] = col_data[row];
            }
        }

        // Verify 0x10 0x00 LaserDisc AC-3 block header
        if (c2_out[0][0] != 0x10u || c2_out[0][1] != 0x00u) {
            stats_.locked = false;
            return;
        }
        ++stats_.blocks_valid_header;

        // Extract 1536-byte ATSC A/52 syncframes from the 2110 usable bytes
        uint64_t byte_pos = 0;
        for (int col = 0; col < 66; ++col) {
            for (int row = (col == 0 ? 2 : 0); row < 32; ++row) {
                uint8_t b = c2_out[col][row];
                if (ac3_idx_ == 0) {
                    if (b == 0x00u) {
                        ++byte_pos;
                        continue;
                    }
                    if (b != 0x0Bu) {
                        ++byte_pos;
                        continue;
                    }
                    // Approximate RF position of syncframe start (40 ms = 1,600,000 RF samples / 2110 bytes)
                    cur_ac3_rf_ = block_start_rf_ + (byte_pos * 1600000ULL) / 2110ULL;
                    ac3_buf_[ac3_idx_++] = b;
                } else if (ac3_idx_ == 1) {
                    if (b != 0x77u) {
                        ac3_idx_ = (b == 0x0Bu) ? 1 : 0;
                        if (ac3_idx_ == 1) ac3_buf_[0] = 0x0Bu;
                        ++byte_pos;
                        continue;
                    }
                    ac3_buf_[ac3_idx_++] = b;
                } else if (ac3_idx_ == 4) {
                    if (b != 0x1Cu) {
                        ac3_idx_ = 0;
                        ++byte_pos;
                        continue;
                    }
                    ac3_buf_[ac3_idx_++] = b;
                } else {
                    ac3_buf_[ac3_idx_++] = b;
                    if (ac3_idx_ == 1536) {
                        Ac3Frame frame;
                        frame.rf_index = cur_ac3_rf_;
                        frame.bytes = ac3_buf_;
                        frame.crc_ok = validate_ac3_frame(frame.bytes);
                        if (frame.crc_ok) {
                            ++stats_.ac3_frames_ok;
                            syms_since_ac3_ok_ = 0;
                            stats_.locked = true;
                        } else {
                            ++stats_.ac3_frames_bad_crc;
                        }
                        if (callback_) callback_(frame);
                        ac3_idx_ = 0;
                    }
                }
                ++byte_pos;
            }
        }
    }
};

} // namespace ac3_rf
