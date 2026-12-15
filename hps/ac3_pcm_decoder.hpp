// ATSC A/52 (Dolby Digital AC-3) 5.1 -> 2.0 stereo 48 kHz PCM decoder wrapper
// using liba52 (statically linked on ARM64 DE25).
#pragma once

#include "ac3_rf_demod.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <stdexcept>

extern "C" {
#include <a52dec/a52.h>
}

namespace ac3_rf {

struct StereoPcmFrame {
    static constexpr size_t kSamplesPerFrame = 1536; // 6 blocks x 256 samples = 32 ms @ 48 kHz
    uint64_t rf_index = 0;
    std::array<int16_t, kSamplesPerFrame * 2> interleaved{}; // L, R, L, R...
    bool valid = false;
    int sample_rate = 48000;
    int bit_rate = 384000;
    int acmod_flags = 0;
};

class Ac3PcmDecoder {
    a52_state_t* state_ = nullptr;
    sample_t* samples_ = nullptr;
    bool use_drc_ = false;
    bool use_dolby_downmix_ = false;

    static int16_t f2s16(sample_t v) {
        long q = std::lround(double(v) * 32767.0);
        return int16_t(std::clamp(q, -32768L, 32767L));
    }

public:
    explicit Ac3PcmDecoder(bool dolby_downmix = false, bool enable_drc = false)
        : use_drc_(enable_drc), use_dolby_downmix_(dolby_downmix) {
        state_ = a52_init(0);
        if (!state_) throw std::runtime_error("a52_init failed");
        samples_ = a52_samples(state_);
    }

    ~Ac3PcmDecoder() {
        if (state_) a52_free(state_);
    }

    Ac3PcmDecoder(const Ac3PcmDecoder&) = delete;
    Ac3PcmDecoder& operator=(const Ac3PcmDecoder&) = delete;

    // Decode a 1536-byte AC-3 syncframe into 1536 stereo int16 PCM frames at 48 kHz.
    // On invalid CRC or liba52 decode error, outputs zeroed silence with valid=false.
    bool decode(const Ac3Frame& in, StereoPcmFrame& out) {
        out.rf_index = in.rf_index;
        out.valid = false;
        out.interleaved.fill(0);
        if (!in.crc_ok) return false;

        int flags = 0, sample_rate = 0, bit_rate = 0;
        // a52_syncinfo takes non-const uint8_t* in liba52 0.7.4 API
        std::array<uint8_t, 1536> buf = in.bytes;
        int len = a52_syncinfo(buf.data(), &flags, &sample_rate, &bit_rate);
        if (len != 1536 || sample_rate != 48000) return false;

        out.sample_rate = sample_rate;
        out.bit_rate = bit_rate;
        out.acmod_flags = flags;

        int out_flags = (use_dolby_downmix_ ? A52_DOLBY : A52_STEREO) | A52_ADJUST_LEVEL;
        sample_t level = 1.0f;
        sample_t bias = 0.0f;
        if (a52_frame(state_, buf.data(), &out_flags, &level, bias) != 0) return false;
        if (!use_drc_) a52_dynrng(state_, nullptr, nullptr);

        for (int blk = 0; blk < 6; ++blk) {
            if (a52_block(state_) != 0) {
                out.interleaved.fill(0);
                return false;
            }
            const sample_t* left = samples_;
            const sample_t* right = samples_ + 256;
            const size_t base = size_t(blk) * 256;
            for (size_t i = 0; i < 256; ++i) {
                out.interleaved[(base + i) * 2 + 0] = f2s16(left[i]);
                out.interleaved[(base + i) * 2 + 1] = f2s16(right[i]);
            }
        }
        out.valid = true;
        return true;
    }
};

} // namespace ac3_rf
