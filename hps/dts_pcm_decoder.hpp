// DTS Coherent Acoustics 5.1 -> 2.0 stereo 44.1 kHz PCM decoder wrapper
// using libdca (statically linked on ARM64 DE25).
#pragma once

#include "dts_iec61937.hpp"
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <stdexcept>
#include <vector>

extern "C" {
#include <dca.h>
}

namespace dts_ld {

struct StereoPcmFrame {
    std::vector<int16_t> interleaved; // L, R, L, R... (pcm_samples * 2 entries)
    uint32_t sample_rate = 44100;
    uint32_t bit_rate = 0;
    uint16_t pcm_samples = 512;
    int amode_flags = 0;
    bool valid = false;
};

class DtsPcmDecoder {
    dca_state_t* state_ = nullptr;
    sample_t* samples_ = nullptr;
    bool use_drc_ = false;
    bool use_dolby_downmix_ = false;

    static int16_t f2s16(sample_t v) {
        long q = std::lround(double(v) * 32767.0);
        return int16_t(std::clamp(q, -32768L, 32767L));
    }

public:
    explicit DtsPcmDecoder(bool dolby_downmix = false, bool enable_drc = false)
        : use_drc_(enable_drc), use_dolby_downmix_(dolby_downmix) {
        state_ = dca_init(0);
        if (!state_) throw std::runtime_error("dca_init failed");
        samples_ = dca_samples(state_);
    }

    ~DtsPcmDecoder() {
        if (state_) dca_free(state_);
    }

    DtsPcmDecoder(const DtsPcmDecoder&) = delete;
    DtsPcmDecoder& operator=(const DtsPcmDecoder&) = delete;

    // Decode a validated 16-bit BE DTS core frame into interleaved stereo int16 PCM at 44.1 kHz.
    // On invalid input or libdca decode error, outputs zeroed silence of fr.pcm_samples with valid=false.
    bool decode(const DtsCoreFrame& in, StereoPcmFrame& out) {
        const size_t fallback_samples = (in.pcm_samples == 1024 || in.pcm_samples == 2048)
                                            ? in.pcm_samples
                                            : 512u;
        out.pcm_samples = uint16_t(fallback_samples);
        out.sample_rate = in.sample_rate ? in.sample_rate : 44100u;
        out.bit_rate = in.bit_rate;
        out.amode_flags = 0;
        out.valid = false;
        out.interleaved.assign(fallback_samples * 2u, 0);
        if (!in.valid || in.core_bytes.size() < 96) return false;

        // libdca reads up to FSIZE+1 bytes (which on legacy 14-bit DTS LDs can report the
        // unpacked 2013/2048/4096 word span rather than the 1792/3584 repacked byte count).
        // Zero-pad generously so dca_syncinfo/dca_frame decode legacy 14-bit frames cleanly.
        const size_t max_quirk_len = in.core_bytes.size() * 2u;
        std::vector<uint8_t> buf(max_quirk_len + 16u, 0);
        std::copy(in.core_bytes.begin(), in.core_bytes.end(), buf.begin());

        int flags = 0, sample_rate = 0, bit_rate = 0, frame_length = 0;
        int len = dca_syncinfo(state_, buf.data(), &flags, &sample_rate, &bit_rate, &frame_length);
        if (len <= 0 || size_t(len) > max_quirk_len || sample_rate <= 0 || frame_length <= 0) {
            return false;
        }

        out.sample_rate = uint32_t(sample_rate);
        out.bit_rate = uint32_t(bit_rate);
        out.amode_flags = flags;

        int out_flags = (use_dolby_downmix_ ? DCA_DOLBY : DCA_STEREO) | DCA_ADJUST_LEVEL;
        level_t level = 1.0f;
        sample_t bias = 0.0f;
        if (dca_frame(state_, buf.data(), &out_flags, &level, bias) != 0) return false;
        if (!use_drc_) dca_dynrng(state_, nullptr, nullptr);

        const int nblocks = dca_blocks_num(state_);
        if (nblocks <= 0 || nblocks > 16) return false;
        const size_t total_samples = size_t(nblocks) * 256u;
        out.pcm_samples = uint16_t(total_samples);
        out.interleaved.assign(total_samples * 2u, 0);

        for (int blk = 0; blk < nblocks; ++blk) {
            if (dca_block(state_) != 0) {
                std::fill(out.interleaved.begin(), out.interleaved.end(), int16_t(0));
                return false;
            }
            const sample_t* left = samples_;
            const sample_t* right = samples_ + 256;
            const size_t base = size_t(blk) * 256u;
            for (size_t i = 0; i < 256; ++i) {
                out.interleaved[(base + i) * 2 + 0] = f2s16(left[i]);
                out.interleaved[(base + i) * 2 + 1] = f2s16(right[i]);
            }
        }
        out.valid = true;
        return true;
    }
};

} // namespace dts_ld
