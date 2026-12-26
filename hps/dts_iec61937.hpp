// DTS LaserDisc (DTS-LD / DTS-CD) frame synchronizer, lossless 14-bit -> 16-bit
// core repacker, and IEC 61937-5 (Type 11/12/13) burst packer for 44.1 kHz HDMI.
#pragma once

#include "audio_return_writer.hpp"
#include <algorithm>
#include <array>
#include <cstdint>
#include <cstring>
#include <deque>
#include <functional>
#include <vector>

namespace dts_ld {

enum class WireFormat : uint8_t {
    none = 0,
    bits14_le = 1, // Standard DTS LaserDisc & DTS-CD (14-bit words in 16-bit LE PCM: 0x1FFF 0xE800 0x07F_)
    bits14_be = 2, // Byte-swapped 14-bit (0xFF1F 0x00E8 0x_F07)
    bits16_be = 3, // Standard 16-bit big-endian core (0x7FFE 0x8001)
    bits16_le = 4, // Byte-swapped 16-bit core (0xFE7F 0x0180)
};

struct DtsCoreFrame {
    WireFormat wire_format = WireFormat::none;
    uint32_t sample_rate = 0;   // 44100 Hz for DTS-LD
    uint32_t bit_rate = 0;      // Nominal core bitrate (bps)
    uint16_t pcm_samples = 512; // 512 (DTS-I), 1024 (DTS-II), or 2048 (DTS-III)
    uint8_t amode = 0;          // DTS channel arrangement (9 = 3F2R = 5.0/5.1)
    bool lfe = false;
    bool valid = false;
    // Standard 16-bit big-endian DTS core bytes (starting with 0x7F 0xFE 0x80 0x01).
    std::vector<uint8_t> core_bytes;
};

struct Iec61937DtsBurst {
    static constexpr uint16_t kPa = 0xF872u;
    static constexpr uint16_t kPb = 0x4E1Fu;
    static constexpr uint16_t kTypeDts1 = 0x000Bu;  // Type 11: 512 samples
    static constexpr uint16_t kTypeDts2 = 0x000Cu;  // Type 12: 1024 samples
    static constexpr uint16_t kTypeDts3 = 0x000Du;  // Type 13: 2048 samples
    static constexpr uint16_t kTypePause = 0x0003u; // IEC 61937-1 Pause burst

    std::vector<audio_return::Sample> frames; // 512, 1024, or 2048 stereo frames
    bool is_pause = true;
};

inline uint32_t dts_sfreq_hz(uint8_t code) {
    static constexpr uint32_t kTable[16] = {
        0, 8000, 16000, 32000, 0, 0, 11025, 22050,
        44100, 0, 0, 12000, 24000, 48000, 0, 0
    };
    return kTable[code & 0xFu];
}

inline uint32_t dts_bitrate_bps(uint8_t code) {
    static constexpr uint32_t kTable[32] = {
        32000, 56000, 64000, 96000, 112000, 128000, 192000, 224000,
        256000, 320000, 384000, 448000, 512000, 576000, 640000, 768000,
        960000, 1024000, 1152000, 1280000, 1344000, 1408000, 1411200, 1472000,
        1536000, 1920000, 2048000, 3072000, 3840000, 0, 0, 0
    };
    return kTable[code & 0x1Fu];
}

inline uint16_t bswap16(uint16_t v) { return uint16_t((v << 8) | (v >> 8)); }

// Unpack `n_words` 14-bit words (in low 14 bits of each uint16_t) MSB-first
// into `out_bytes` packed big-endian 16-bit core bytes.
inline void unpack_14bit_to_bytes(const uint16_t* words, size_t n_words, bool swap_word_bytes,
                                  uint8_t* out_bytes, size_t out_len) {
    uint32_t bitbuf = 0;
    int bits = 0;
    size_t out_pos = 0;
    for (size_t i = 0; i < n_words && out_pos < out_len; ++i) {
        uint16_t w = swap_word_bytes ? bswap16(words[i]) : words[i];
        bitbuf = (bitbuf << 14) | uint32_t(w & 0x3FFFu);
        bits += 14;
        while (bits >= 8 && out_pos < out_len) {
            bits -= 8;
            out_bytes[out_pos++] = uint8_t((bitbuf >> bits) & 0xFFu);
        }
    }
    while (out_pos < out_len) out_bytes[out_pos++] = 0;
}

// Pack standard 16-bit BE DTS core bytes into 14-bit LE-in-16-bit PCM words
// (sign-extended in bits 15:14, matching real DTS LaserDisc & DTS-CD EFM data).
inline std::vector<int16_t> pack_bytes_to_14bit_le(const uint8_t* core, size_t core_len,
                                                   size_t total_words) {
    std::vector<int16_t> out(total_words, 0);
    uint32_t bitbuf = 0;
    int bits = 0;
    size_t in_pos = 0;
    for (size_t w = 0; w < total_words; ++w) {
        while (bits < 14) {
            uint8_t b = (in_pos < core_len) ? core[in_pos++] : 0u;
            bitbuf = (bitbuf << 8) | b;
            bits += 8;
        }
        bits -= 14;
        uint16_t v = uint16_t((bitbuf >> bits) & 0x3FFFu);
        // Sign-extend bit 13 into bits 15:14 (standard DTS-CD/LD -12 dBFS envelope)
        if (v & 0x2000u) v |= 0xC000u;
        out[w] = int16_t(v);
    }
    return out;
}

// Parse a 16-bit big-endian DTS core header (at least 11 bytes starting with 7F FE 80 01).
struct DtsHeaderInfo {
    bool ok = false;
    uint16_t pcm_samples = 0;
    uint16_t fsize = 0; // Packed 16-bit core byte count
    uint32_t sample_rate = 0;
    uint32_t bit_rate = 0;
    uint8_t amode = 0;
    bool lfe = false;
};

inline DtsHeaderInfo parse_dts_core_header(const uint8_t* h, size_t len) {
    DtsHeaderInfo info{};
    if (len < 11) return info;
    if (h[0] != 0x7Fu || h[1] != 0xFEu || h[2] != 0x80u || h[3] != 0x01u) return info;

    // ETSI TS 102 114 Table 5-2:
    // bit 32: FTYPE(1), 33..37: SHORT(5), 38: CPF(1), 39..45: NBLKS(7),
    // 46..59: FSIZE(14), 60..65: AMODE(6), 66..69: SFREQ(4), 70..74: RATE(5),
    // ..., 85..86: LFF(2)
    const uint8_t ftype = (h[4] >> 7) & 1u;
    const uint8_t nblks_raw = uint8_t(((h[4] & 1u) << 6) | (h[5] >> 2));
    const uint16_t nblks = uint16_t(nblks_raw + 1u);
    const uint16_t fsize = uint16_t((((uint16_t(h[5] & 3u) << 12) |
                                      (uint16_t(h[6]) << 4) |
                                      uint16_t(h[7] >> 4)) + 1u));
    const uint8_t amode = uint8_t(((h[7] & 0x0Fu) << 2) | (h[8] >> 6));
    const uint8_t sfreq_code = uint8_t((h[8] >> 2) & 0x0Fu);
    const uint8_t rate_code = uint8_t(((h[8] & 3u) << 3) | (h[9] >> 5));
    const uint8_t lff = uint8_t((h[10] >> 1) & 3u);

    const uint32_t sr = dts_sfreq_hz(sfreq_code);
    const uint16_t samples = uint16_t(nblks * 32u);
    if (ftype != 1u || sr == 0 || fsize < 96 || fsize > 16384) return info;
    if (samples != 512 && samples != 1024 && samples != 2048) return info;
    if (lff == 3u) return info; // Reserved in ETSI TS 102 114

    info.ok = true;
    info.pcm_samples = samples;
    info.fsize = fsize;
    info.sample_rate = sr;
    info.bit_rate = dts_bitrate_bps(rate_code);
    info.amode = amode;
    info.lfe = (lff == 1u || lff == 2u);
    return info;
}

// Detect wire format from 3 consecutive 16-bit PCM words (left/right stream).
inline WireFormat detect_sync_words(uint16_t w0, uint16_t w1, uint16_t w2) {
    if (w0 == 0x1FFFu && w1 == 0xE800u && (w2 & 0xFFF0u) == 0x07F0u)
        return WireFormat::bits14_le;
    if (w0 == 0xFF1Fu && w1 == 0x00E8u && (bswap16(w2) & 0xFFF0u) == 0x07F0u)
        return WireFormat::bits14_be;
    if (w0 == 0x7FFEu && w1 == 0x8001u)
        return WireFormat::bits16_be;
    if (w0 == 0xFE7Fu && w1 == 0x0180u)
        return WireFormat::bits16_le;
    return WireFormat::none;
}

// Pack one validated 16-bit BE DTS core frame into an IEC 61937-5 burst
// (Type 11 = 512 samples, Type 12 = 1024 samples, Type 13 = 2048 samples).
inline void pack_iec61937_dts(const DtsCoreFrame& fr, Iec61937DtsBurst& out) {
    const size_t n_frames = (fr.pcm_samples == 1024 || fr.pcm_samples == 2048) ? fr.pcm_samples : 512u;
    out.frames.assign(n_frames, audio_return::Sample{0, 0, 3});

    const size_t n_bytes = fr.core_bytes.size();
    const size_t payload_words = (n_bytes + 1) / 2;
    const size_t max_payload_words = n_frames * 2 - 4; // 4 words for Pa/Pb/Pc/Pd
    if (!fr.valid || n_bytes < 96 || payload_words > max_payload_words ||
        (n_bytes * 8u) > 0xFFFFu) {
        out.frames[0] = {int16_t(Iec61937DtsBurst::kPa), int16_t(Iec61937DtsBurst::kPb), 3};
        out.frames[1] = {int16_t(Iec61937DtsBurst::kTypePause), int16_t(0x0020u), 3};
        out.is_pause = true;
        return;
    }

    uint16_t pc = Iec61937DtsBurst::kTypeDts1;
    if (n_frames == 1024) pc = Iec61937DtsBurst::kTypeDts2;
    else if (n_frames == 2048) pc = Iec61937DtsBurst::kTypeDts3;
    const uint16_t pd_bits = uint16_t(n_bytes * 8u);

    out.frames[0] = {int16_t(Iec61937DtsBurst::kPa), int16_t(Iec61937DtsBurst::kPb), 3};
    out.frames[1] = {int16_t(pc), int16_t(pd_bits), 3};

    // Pack big-endian 16-bit payload words (matching ffmpeg spdifenc.c bit-for-bit)
    const size_t stereo_pairs = (payload_words + 1) / 2;
    for (size_t k = 0; k < stereo_pairs; ++k) {
        auto get_b = [&](size_t idx) -> uint8_t { return idx < n_bytes ? fr.core_bytes[idx] : 0u; };
        const size_t b = k * 4;
        const uint16_t w0 = uint16_t((uint16_t(get_b(b + 0)) << 8) | get_b(b + 1));
        const uint16_t w1 = uint16_t((uint16_t(get_b(b + 2)) << 8) | get_b(b + 3));
        out.frames[2 + k] = {int16_t(w0), int16_t(w1), 3};
    }
    out.is_pause = false;
}

inline void pack_iec61937_dts_pause(Iec61937DtsBurst& out, size_t n_frames = 512) {
    out.frames.assign(n_frames, audio_return::Sample{0, 0, 3});
    out.frames[0] = {int16_t(Iec61937DtsBurst::kPa), int16_t(Iec61937DtsBurst::kPb), 3};
    out.frames[1] = {int16_t(Iec61937DtsBurst::kTypePause), int16_t(0x0020u), 3};
    out.is_pause = true;
}

// Streaming EFM 16-bit stereo PCM -> validated 16-bit BE DTS core frame extractor.
// Requires >= 2 consecutive stride-consistent syncwords before declaring lock,
// eliminating false locks on regular music PCM or noise.
class DtsStreamExtractor {
public:
    struct Stats {
        uint64_t stereo_samples_in = 0;
        uint64_t frames_ok = 0;
        uint64_t sync_losses = 0;
        uint64_t bad_quality_frames = 0;
        WireFormat detected_format = WireFormat::none;
        uint32_t sample_rate = 0;
        uint32_t bit_rate = 0;
        uint16_t pcm_samples = 0;
        bool locked = false;
    };

    using Callback = std::function<void(const DtsCoreFrame&)>;

    explicit DtsStreamExtractor(Callback cb = nullptr) : cb_(std::move(cb)) {}

    void reset() {
        words_.clear();
        qual_.clear();
        stats_ = Stats{};
        locked_ = false;
        locked_fmt_ = WireFormat::none;
        locked_stride_words_ = 0;
        miss_count_ = 0;
    }

    // Feed interleaved 16-bit stereo EFM PCM samples + CIRC quality flags (bit 0 = error, bit 1 = concealed).
    void push_efm_samples(const int16_t* interleaved_lr, const uint8_t* quality_lr, size_t stereo_frames) {
        stats_.stereo_samples_in += stereo_frames;
        for (size_t i = 0; i < stereo_frames * 2; ++i) {
            words_.push_back(uint16_t(interleaved_lr[i]));
            qual_.push_back(quality_lr ? uint8_t(quality_lr[i] != 0) : 0u);
        }
        process();
    }

    const Stats& stats() const { return stats_; }

private:
    static constexpr size_t kMaxFrameWords = 4096; // 2048 stereo samples = 4096 16-bit words

    Callback cb_;
    std::deque<uint16_t> words_;
    std::deque<uint8_t> qual_;
    Stats stats_{};
    bool locked_ = false;
    WireFormat locked_fmt_ = WireFormat::none;
    size_t locked_stride_words_ = 0;
    int miss_count_ = 0;

    bool peek_header(size_t offset, WireFormat fmt, DtsHeaderInfo& info) const {
        if (offset + 10 > words_.size()) return false;
        uint8_t hdr[16]{};
        if (fmt == WireFormat::bits14_le || fmt == WireFormat::bits14_be) {
            uint16_t w[10];
            for (size_t i = 0; i < 10; ++i) w[i] = words_[offset + i];
            unpack_14bit_to_bytes(w, 10, fmt == WireFormat::bits14_be, hdr, 16);
        } else {
            for (size_t i = 0; i < 8; ++i) {
                uint16_t v = (fmt == WireFormat::bits16_le) ? bswap16(words_[offset + i]) : words_[offset + i];
                hdr[i * 2 + 0] = uint8_t(v >> 8);
                hdr[i * 2 + 1] = uint8_t(v & 0xFFu);
            }
        }
        info = parse_dts_core_header(hdr, 16);
        return info.ok;
    }

    void extract_and_emit(WireFormat fmt, const DtsHeaderInfo& info, size_t stride_words) {
        DtsCoreFrame fr;
        fr.wire_format = fmt;
        fr.sample_rate = info.sample_rate;
        fr.bit_rate = info.bit_rate;
        fr.pcm_samples = info.pcm_samples;
        fr.amode = info.amode;
        fr.lfe = info.lfe;

        // Check CIRC error flags across the active core payload words.
        // Legacy 1997-1999 14-bit DTS LaserDisc encoders store the unpacked 14-bit word/byte span
        // (e.g. FSIZE+1 = 2013 or 2048 for 512-sample frames, 4096 for 1024-sample frames) rather
        // than the repacked 16-bit byte count (1792 / 3584). Clamp cleanly to max_packed_bytes.
        const bool is_14bit = (fmt == WireFormat::bits14_le || fmt == WireFormat::bits14_be);
        const size_t max_packed_bytes = is_14bit ? ((stride_words * 14u) / 8u) : (stride_words * 2u);
        size_t effective_fsize = size_t(info.fsize);
        if (is_14bit && effective_fsize > max_packed_bytes && effective_fsize <= stride_words * 2u) {
            effective_fsize = max_packed_bytes;
        }
        size_t needed_words = is_14bit
                                  ? ((effective_fsize * 8u + 13u) / 14u)
                                  : ((effective_fsize + 1u) / 2u);
        if (needed_words > stride_words) {
            fr.valid = false;
        } else {
            bool any_bad = false;
            for (size_t i = 0; i < needed_words; ++i) {
                if (qual_[i]) { any_bad = true; break; }
            }
            if (any_bad) {
                ++stats_.bad_quality_frames;
                fr.valid = false;
            } else {
                fr.core_bytes.resize(effective_fsize);
                if (is_14bit) {
                    std::vector<uint16_t> tmp(needed_words);
                    for (size_t i = 0; i < needed_words; ++i) tmp[i] = words_[i];
                    unpack_14bit_to_bytes(tmp.data(), needed_words, fmt == WireFormat::bits14_be,
                                          fr.core_bytes.data(), effective_fsize);
                } else {
                    for (size_t i = 0; i < needed_words; ++i) {
                        uint16_t v = (fmt == WireFormat::bits16_le) ? bswap16(words_[i]) : words_[i];
                        if (i * 2 < effective_fsize) fr.core_bytes[i * 2] = uint8_t(v >> 8);
                        if (i * 2 + 1 < effective_fsize) fr.core_bytes[i * 2 + 1] = uint8_t(v & 0xFFu);
                    }
                }
                fr.valid = true;
                ++stats_.frames_ok;
            }
        }
        stats_.detected_format = fmt;
        stats_.sample_rate = info.sample_rate;
        stats_.bit_rate = info.bit_rate;
        stats_.pcm_samples = info.pcm_samples;
        stats_.locked = true;
        if (cb_) cb_(fr);
    }

    void drop_words(size_t n) {
        words_.erase(words_.begin(), words_.begin() + ptrdiff_t(n));
        qual_.erase(qual_.begin(), qual_.begin() + ptrdiff_t(n));
    }

    void process() {
        while (true) {
            if (!locked_) {
                // Need at least 2 frames + header to confirm consecutive syncword stride
                size_t scan = 0;
                bool found = false;
                while (scan + 12 <= words_.size()) {
                    WireFormat fmt = detect_sync_words(words_[scan], words_[scan + 1], words_[scan + 2]);
                    if (fmt != WireFormat::none) {
                        DtsHeaderInfo h1{};
                        if (peek_header(scan, fmt, h1) && h1.sample_rate == 44100) {
                            const size_t stride = size_t(h1.pcm_samples) * 2u; // stereo words per frame
                            if (scan + stride + 10 > words_.size()) {
                                // Wait for more samples to confirm next syncword
                                if (scan > 0) drop_words(scan);
                                return;
                            }
                            WireFormat fmt2 = detect_sync_words(words_[scan + stride],
                                                                words_[scan + stride + 1],
                                                                words_[scan + stride + 2]);
                            DtsHeaderInfo h2{};
                            if (fmt2 == fmt && peek_header(scan + stride, fmt, h2) &&
                                h2.pcm_samples == h1.pcm_samples && h2.sample_rate == 44100) {
                                if (scan > 0) drop_words(scan);
                                locked_ = true;
                                locked_fmt_ = fmt;
                                locked_stride_words_ = stride;
                                miss_count_ = 0;
                                found = true;
                                break;
                            }
                        }
                    }
                    ++scan;
                }
                if (!found) {
                    if (words_.size() > 16) drop_words(words_.size() - 16);
                    return;
                }
            }

            // Locked: consume one complete stride_words frame at offset 0
            if (words_.size() < locked_stride_words_) return;
            WireFormat fmt = detect_sync_words(words_[0], words_[1], words_[2]);
            DtsHeaderInfo h{};
            if (fmt == locked_fmt_ && peek_header(0, fmt, h) &&
                size_t(h.pcm_samples) * 2u == locked_stride_words_ && h.sample_rate == 44100) {
                miss_count_ = 0;
                extract_and_emit(fmt, h, locked_stride_words_);
                drop_words(locked_stride_words_);
            } else {
                // Brief dropout flywheel: emit invalid/muted frame up to 4 frames before unlocking
                ++miss_count_;
                DtsCoreFrame bad{};
                bad.pcm_samples = uint16_t(locked_stride_words_ / 2u);
                bad.sample_rate = 44100;
                bad.valid = false;
                if (cb_) cb_(bad);
                if (miss_count_ >= 4) {
                    locked_ = false;
                    stats_.locked = false;
                    ++stats_.sync_losses;
                    drop_words(2); // Re-scan cleanly
                } else {
                    drop_words(locked_stride_words_);
                }
            }
        }
    }
};

} // namespace dts_ld
