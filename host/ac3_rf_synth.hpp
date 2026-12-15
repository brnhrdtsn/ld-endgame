// Spec-exact LaserDisc AC-3 RF synthetic encoder / RF generator for verification.
// Encodes real 1536-byte 48 kHz 384 kbps AC-3 syncframes through:
//   AC-3 syncframes (0x0B77 ... 0x1C) -> 0x10 0x00 + zero-padded 66x32 blocks
//     -> C2 RS(36,32) -> C1 RS(37,33) -> 72x37 frames
//     -> 160-symbol framing ([0,1,1,3, fn, 0,0,0,0] + 148 payload symbols)
//     -> differential QPSK -> RRC pulse shaping (alpha = 0.7) -> 2.88 MHz RF
// Supports generating at 8.0 MSPS (ASH1 rate) OR 40.0 MSPS (full ADC RF rate),
// with optional AWGN, carrier/symbol frequency offsets, 2.301 MHz FM interference,
// and burst RF dropouts.
#pragma once

#include "../hps/ac3_rs.hpp"
#include "../hps/ac3_rf_demod.hpp"
#include <array>
#include <cmath>
#include <cstdint>
#include <random>
#include <stdexcept>
#include <vector>

namespace ac3_synth {

struct ChannelParams {
    double sample_rate = 8000000.0; // 8.0 MSPS or 40.0 MSPS
    double carrier_offset_hz = 0.0; // e.g., +/-1500 Hz
    double symbol_ppm = 0.0;        // e.g., +/-500 ppm
    double carrier_phase_rad = 0.37;
    double ac3_amplitude = 2000.0;  // Typical ASH1 scale
    double snr_db = 40.0;           // In-band SNR (in 288 kHz symbol bandwidth); >=80 = noiseless
    double fm_left_amp = 0.0;       // Interfering 2.301 MHz analog FM carrier amplitude
    // Optional RF dropout burst (zeroes RF samples in [dropout_start_s, dropout_end_s))
    double dropout_start_s = -1.0;
    double dropout_end_s = -1.0;
    uint32_t seed = 0xAC300001u;
};

// Encode a list of 1536-byte AC-3 syncframes into raw DQPSK symbols (0..3).
// Every 4 superframes (4 * 2110 = 8440 bytes) hold 5 AC-3 frames (5 * 1536 = 7680 bytes)
// with zero padding spread cleanly across blocks.
inline std::vector<uint8_t> encode_ac3_to_symbols(const std::vector<std::array<uint8_t, 1536>>& frames,
                                                  size_t pad_lead_symbols = 500,
                                                  size_t pad_tail_blocks = 2) {
    // Pack into 2110-byte block payloads matching the exact 5:4 cadence (1920 bytes/block avg):
    // Place frames continuously with 152 zero-pad bytes after every frame so 5 frames + 5*152
    // = 5*1688 = 8440 = 4 * 2110 bytes exactly!
    std::vector<uint8_t> stream;
    stream.reserve(frames.size() * 1688 + pad_tail_blocks * 2110);
    for (const auto& f : frames) {
        if (!ac3_rf::validate_ac3_frame(f)) {
            throw std::runtime_error("Input AC-3 frame failed ATSC A/52 validation");
        }
        stream.insert(stream.end(), f.begin(), f.end());
        stream.insert(stream.end(), 152, 0x00u);
    }
    // Pad to complete 2110-byte blocks + trailing blocks so decoder flushes cleanly
    size_t rem = stream.size() % 2110;
    if (rem) stream.insert(stream.end(), 2110 - rem, 0x00u);
    stream.insert(stream.end(), pad_tail_blocks * 2110, 0x00u);

    const size_t num_blocks = stream.size() / 2110;
    std::vector<uint8_t> syms;
    syms.reserve(pad_lead_symbols + num_blocks * 72 * 160);
    // Arbitrary leading idle symbols (simulates mid-stream acquisition)
    for (size_t i = 0; i < pad_lead_symbols; ++i) {
        syms.push_back(uint8_t((i * 3 + 1) & 3));
    }

    for (size_t blk = 0; blk < num_blocks; ++blk) {
        // 1. Fill 66 x 32 data matrix (column-major), with 0x10 0x00 at col 0, rows 0..1
        std::array<std::array<uint8_t, 36>, 66> c2_cols{};
        c2_cols[0][0] = 0x10u;
        c2_cols[0][1] = 0x00u;
        size_t pos = blk * 2110;
        for (int col = 0; col < 66; ++col) {
            for (int row = (col == 0 ? 2 : 0); row < 32; ++row) {
                c2_cols[col][row] = stream[pos++];
            }
            // 2. Encode C2 RS(36, 32) parity into rows 32..35
            ac3_rf::RsC2::encode(c2_cols[col].data());
        }

        // 3. Encode C1 RS(37, 33) on each of the 36 rows (2 interleaved codewords/row)
        std::array<std::array<uint8_t, 37>, 72> raw_frames{};
        std::array<uint8_t, 37> cw1{}, cw2{};
        for (int row = 0; row < 36; ++row) {
            for (int i = 0; i < 33; ++i) {
                cw1[i] = c2_cols[i * 2][row];
                cw2[i] = c2_cols[i * 2 + 1][row];
            }
            ac3_rf::RsC1::encode(cw1.data());
            ac3_rf::RsC1::encode(cw2.data());
            for (int i = 0; i < 37; ++i) {
                int i1 = i * 2;
                int i2 = i * 2 + 1;
                raw_frames[row * 2 + i1 / 37][i1 % 37] = cw1[i];
                raw_frames[row * 2 + i2 / 37][i2 % 37] = cw2[i];
            }
        }

        // 4. Emit 72 frames of 160 symbols each: [0,1,1,3, fn, 0,0,0,0] + 37 payload bytes
        for (int fn = 0; fn < 72; ++fn) {
            syms.push_back(0); syms.push_back(1); syms.push_back(1); syms.push_back(3);
            syms.push_back(uint8_t((fn >> 6) & 3));
            syms.push_back(uint8_t((fn >> 4) & 3));
            syms.push_back(uint8_t((fn >> 2) & 3));
            syms.push_back(uint8_t(fn & 3));
            syms.push_back(0); syms.push_back(0); syms.push_back(0); syms.push_back(0);
            for (int b = 0; b < 37; ++b) {
                uint8_t v = raw_frames[fn][b];
                syms.push_back(uint8_t((v >> 6) & 3));
                syms.push_back(uint8_t((v >> 4) & 3));
                syms.push_back(uint8_t((v >> 2) & 3));
                syms.push_back(uint8_t(v & 3));
            }
        }
    }
    return syms;
}

// Modulate differential QPSK symbols (0..3) onto a 2.88 MHz RF carrier with RRC
// pulse shaping (alpha = 0.7) at arbitrary sample_rate (8 MSPS or 40 MSPS).
inline std::vector<float> modulate_dqpsk_rf(const std::vector<uint8_t>& syms,
                                            const ChannelParams& p) {
    constexpr double kPi = 3.14159265358979323846;
    constexpr double kAlpha = 0.7;
    const double sym_rate = 288000.0 * (1.0 + p.symbol_ppm * 1e-6);
    const double sps = p.sample_rate / sym_rate;
    const size_t total_samples = size_t(std::ceil((syms.size() + 12) * sps));

    // Differential phase encoding (verified on real Pioneer/Dolby LaserDisc AC-3 RF):
    // symbol 0->0 deg, 1->-90 (270), 2->+90, 3->180
    static constexpr int kDeltaPhase[4] = {0, 3, 1, 2}; // in units of 90 deg
    std::vector<float> sym_i(syms.size() + 1), sym_q(syms.size() + 1);
    int state = 0; // phase index 0..3 -> 45, 135, 225, 315 deg
    const double inv_sqrt2 = 1.0 / std::sqrt(2.0);
    auto set_pt = [&](size_t idx, int st) {
        double ang = (st * 0.5 + 0.25) * kPi;
        sym_i[idx] = float(std::cos(ang));
        sym_q[idx] = float(std::sin(ang));
    };
    set_pt(0, state);
    for (size_t k = 0; k < syms.size(); ++k) {
        state = (state + kDeltaPhase[syms[k] & 3u]) & 3;
        set_pt(k + 1, state);
    }
    (void)inv_sqrt2;

    // Evaluate RRC pulse shape h(t) directly around each symbol (+/-4 symbol span)
    auto rrc = [](double t) -> double {
        if (std::abs(t) < 1e-12) return 1.0 - kAlpha + 4.0 * kAlpha / kPi;
        if (std::abs(std::abs(4.0 * kAlpha * t) - 1.0) < 1e-9) {
            double a = kPi / (4.0 * kAlpha);
            return (kAlpha / std::sqrt(2.0)) * ((1.0 + 2.0 / kPi) * std::sin(a) + (1.0 - 2.0 / kPi) * std::cos(a));
        }
        double num = std::sin(kPi * t * (1.0 - kAlpha)) + 4.0 * kAlpha * t * std::cos(kPi * t * (1.0 + kAlpha));
        double den = kPi * t * (1.0 - std::pow(4.0 * kAlpha * t, 2.0));
        return num / den;
    };

    std::vector<float> rf(total_samples, 0.0f);
    const double fc = 2880000.0 + p.carrier_offset_hz;
    const double w_c = 2.0 * kPi * fc / p.sample_rate;
    const double w_fm = 2.0 * kPi * 2301136.0 / p.sample_rate;

    std::mt19937 rng(p.seed);
    // In-band SNR (Es/N0) -> total sample noise sigma across Nyquist bandwidth fs/2
    const double sig_rms = p.ac3_amplitude / std::sqrt(2.0);
    const double noise_sigma = (p.snr_db >= 80.0)
        ? 0.0
        : sig_rms * std::pow(10.0, -p.snr_db / 20.0) * std::sqrt(p.sample_rate / (2.0 * sym_rate));
    std::normal_distribution<double> gauss(0.0, noise_sigma > 0.0 ? noise_sigma : 1.0);

    const int span = 4;
    const double lead = 6.0;
    for (size_t n = 0; n < total_samples; ++n) {
        double t_sym = double(n) / sps - lead;
        int k0 = int(std::floor(t_sym)) - span;
        int k1 = k0 + 2 * span + 1;
        if (k0 < 0) k0 = 0;
        if (k1 >= int(sym_i.size())) k1 = int(sym_i.size()) - 1;
        double bi = 0.0, bq = 0.0;
        for (int k = k0; k <= k1; ++k) {
            double h = rrc(t_sym - double(k));
            bi += sym_i[k] * h;
            bq += sym_q[k] * h;
        }
        double ang = w_c * double(n) + p.carrier_phase_rad;
        double sample = p.ac3_amplitude * (bi * std::cos(ang) - bq * std::sin(ang));
        if (p.fm_left_amp > 0.0) {
            // FM-modulated 2.301 MHz analog left audio carrier (+/-75 kHz deviation @ 1 kHz)
            double t_sec = double(n) / p.sample_rate;
            double fm_phase = w_fm * double(n) + 75.0 * std::sin(2.0 * kPi * 1000.0 * t_sec);
            sample += p.fm_left_amp * std::cos(fm_phase);
        }
        if (noise_sigma > 0.0) sample += gauss(rng);

        double t_sec = double(n) / p.sample_rate;
        if (p.dropout_start_s >= 0.0 && t_sec >= p.dropout_start_s && t_sec < p.dropout_end_s) {
            sample = 0.0;
        }
        rf[n] = float(sample);
    }
    return rf;
}

} // namespace ac3_synth
