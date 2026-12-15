// IEC 61937-1 / IEC 61937-3 AC-3 (Dolby Digital 5.1) burst packer for
// bit-transparent 16-bit 48 kHz HDMI I2S passthrough (ADV7513 Non-PCM mode).
#pragma once
#include "ac3_rf_demod.hpp"
#include "audio_return_writer.hpp"
#include <array>
#include <cstdint>

namespace ac3_rf {

struct Iec61937Burst {
    static constexpr size_t kFramesPerBurst = 1536; // 32 ms @ 48 kHz (IEC 61937-3)
    static constexpr uint16_t kPa = 0xF872u;
    static constexpr uint16_t kPb = 0x4E1Fu;
    static constexpr uint16_t kTypeAc3 = 0x0001u;
    static constexpr uint16_t kTypePause = 0x0003u;

    std::array<audio_return::Sample, kFramesPerBurst> frames{};
    bool is_pause = true;
};

// Pack one validated 1,536-byte 384 kbps / 48 kHz AC-3 syncframe into a
// 1,536-frame (32 ms) IEC 61937-3 burst. AC-3 payload bytes are big-endian
// packed into 16-bit IEC 60958 words so byte 0 (0x0B) is MSB of word 0 (0x0B77).
inline void pack_iec61937_ac3(const Ac3Frame& fr, Iec61937Burst& out) {
    out.frames.fill(audio_return::Sample{0, 0, 3});
    if (!fr.crc_ok || fr.bytes[0] != 0x0Bu || fr.bytes[1] != 0x77u) {
        // IEC 61937-1 Table 5 pause burst keeps AVR locked and cleanly muted.
        out.frames[0] = {int16_t(Iec61937Burst::kPa), int16_t(Iec61937Burst::kPb), 3};
        out.frames[1] = {int16_t(Iec61937Burst::kTypePause), int16_t(0x0020u), 3};
        out.is_pause = true;
        return;
    }

    const uint16_t bsmod = uint16_t(fr.bytes[5] & 0x07u);
    const uint16_t pc = uint16_t(Iec61937Burst::kTypeAc3 | (bsmod << 8));
    const uint16_t pd_bits = uint16_t(fr.bytes.size() * 8u); // 12,288 bits = 0x3000

    out.frames[0] = {int16_t(Iec61937Burst::kPa), int16_t(Iec61937Burst::kPb), 3};
    out.frames[1] = {int16_t(pc), int16_t(pd_bits), 3};

    // 1,536 bytes = 384 stereo 16-bit frames (frames[2 .. 385]); frames[386 .. 1535] = 0
    for (size_t k = 0; k < fr.bytes.size() / 4; ++k) {
        const size_t b = k * 4;
        const uint16_t w0 = uint16_t((uint16_t(fr.bytes[b + 0]) << 8) | fr.bytes[b + 1]);
        const uint16_t w1 = uint16_t((uint16_t(fr.bytes[b + 2]) << 8) | fr.bytes[b + 3]);
        out.frames[2 + k] = {int16_t(w0), int16_t(w1), 3};
    }
    out.is_pause = false;
}

inline void pack_iec61937_pause(Iec61937Burst& out) {
    out.frames.fill(audio_return::Sample{0, 0, 3});
    out.frames[0] = {int16_t(Iec61937Burst::kPa), int16_t(Iec61937Burst::kPb), 3};
    out.frames[1] = {int16_t(Iec61937Burst::kTypePause), int16_t(0x0020u), 3};
    out.is_pause = true;
}

} // namespace ac3_rf
