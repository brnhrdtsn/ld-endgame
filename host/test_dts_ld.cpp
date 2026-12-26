// Self-checking test suite for DTS LaserDisc (DTS-LD / DTS-CD):
//   - 14-bit LE/BE & 16-bit BE/LE frame sync + lossless 14-bit -> 16-bit core repack
//   - Byte-for-byte IEC 61937-5 Type 11 burst match against ffmpeg -f spdif
//   - IEC 61937 Pause burst packing
//   - libdca 5.1 -> 2.0 stereo 44.1 kHz downmix + Goertzel channel/tone verification
//   - Music LPCM & white-noise negative control (0 false locks)
//   - CIRC quality-flag rejection, 2-frame dropout flywheel, and 5-frame re-lock
//   - Fail-closed audio_return::Writer::begin word-27 check (0x414D000A)
#include "../hps/dts_iec61937.hpp"
#include "../hps/dts_pcm_decoder.hpp"
#include <cassert>
#include <cmath>
#include <cstdint>
#include <fstream>
#include <iostream>
#include <random>
#include <stdexcept>
#include <vector>

namespace {

std::vector<uint8_t> read_file_bytes(const char* path) {
    std::ifstream in(path, std::ios::binary);
    if (!in) throw std::runtime_error(std::string("failed to open ") + path);
    return std::vector<uint8_t>((std::istreambuf_iterator<char>(in)),
                                std::istreambuf_iterator<char>());
}

std::vector<std::vector<uint8_t>> split_dts_frames(const std::vector<uint8_t>& raw) {
    std::vector<std::vector<uint8_t>> frames;
    size_t pos = 0;
    while (pos + 11 <= raw.size()) {
        auto hdr = dts_ld::parse_dts_core_header(raw.data() + pos, raw.size() - pos);
        if (!hdr.ok || pos + hdr.fsize > raw.size()) break;
        frames.emplace_back(raw.begin() + ptrdiff_t(pos), raw.begin() + ptrdiff_t(pos + hdr.fsize));
        pos += hdr.fsize;
    }
    assert(pos == raw.size() && !frames.empty());
    return frames;
}

double goertzel_mag(const std::vector<int16_t>& stereo, int ch, double freq_hz, double fs) {
    const size_t n = stereo.size() / 2;
    const size_t start = n / 4; // skip decoder transient
    const size_t len = n - start;
    const double w = 2.0 * M_PI * freq_hz / fs;
    const double coeff = 2.0 * std::cos(w);
    double s1 = 0.0, s2 = 0.0;
    for (size_t i = 0; i < len; ++i) {
        const double x = double(stereo[(start + i) * 2 + size_t(ch)]) / 32768.0;
        const double s0 = x + coeff * s1 - s2;
        s2 = s1;
        s1 = s0;
    }
    const double power = s1 * s1 + s2 * s2 - coeff * s1 * s2;
    return std::sqrt(std::max(0.0, power)) / double(len);
}

void test_wire_format(const char* label, dts_ld::WireFormat fmt,
                      const std::vector<std::vector<uint8_t>>& truth) {
    // Prefix 137 non-DTS stereo samples to test unaligned acquisition
    std::vector<int16_t> pcm(137 * 2, 0);
    for (size_t i = 0; i < pcm.size(); ++i) pcm[i] = int16_t((i * 199 + 17) & 0x3FFF);

    for (const auto& core : truth) {
        const size_t stride_words = 512 * 2;
        if (fmt == dts_ld::WireFormat::bits14_le || fmt == dts_ld::WireFormat::bits14_be) {
            auto words = dts_ld::pack_bytes_to_14bit_le(core.data(), core.size(), stride_words);
            if (fmt == dts_ld::WireFormat::bits14_be) {
                for (auto& w : words) w = int16_t(dts_ld::bswap16(uint16_t(w)));
            }
            pcm.insert(pcm.end(), words.begin(), words.end());
        } else {
            std::vector<int16_t> words(stride_words, 0);
            for (size_t i = 0; i * 2 < core.size(); ++i) {
                uint8_t b0 = core[i * 2];
                uint8_t b1 = (i * 2 + 1 < core.size()) ? core[i * 2 + 1] : 0u;
                uint16_t w = uint16_t((uint16_t(b0) << 8) | b1);
                if (fmt == dts_ld::WireFormat::bits16_le) w = dts_ld::bswap16(w);
                words[i] = int16_t(w);
            }
            pcm.insert(pcm.end(), words.begin(), words.end());
        }
    }

    std::vector<dts_ld::DtsCoreFrame> got;
    dts_ld::DtsStreamExtractor ext([&](const dts_ld::DtsCoreFrame& fr) { got.push_back(fr); });
    // Feed in odd-sized chunks (e.g. 97 stereo samples) to stress streaming boundaries
    const size_t total_stereo = pcm.size() / 2;
    for (size_t off = 0; off < total_stereo; off += 97) {
        const size_t chunk = std::min<size_t>(97, total_stereo - off);
        ext.push_efm_samples(pcm.data() + off * 2, nullptr, chunk);
    }

    assert(got.size() == truth.size());
    assert(ext.stats().locked);
    assert(ext.stats().detected_format == fmt);
    assert(ext.stats().frames_ok == truth.size());
    assert(ext.stats().sync_losses == 0);
    for (size_t i = 0; i < truth.size(); ++i) {
        assert(got[i].valid);
        assert(got[i].sample_rate == 44100);
        assert(got[i].pcm_samples == 512);
        assert(got[i].amode == 9 && got[i].lfe);
        assert(got[i].core_bytes == truth[i]);
    }
    std::cout << "[PASS] Wire format " << label << ": " << got.size() << "/" << truth.size()
              << " bit-exact DTS core frames\n";
}

void test_iec61937_vs_ffmpeg(const std::vector<std::vector<uint8_t>>& truth,
                             const std::vector<uint8_t>& ref_spdif) {
    assert(ref_spdif.size() == truth.size() * 2048u);
    std::vector<uint8_t> packed_all;
    packed_all.reserve(ref_spdif.size());

    dts_ld::Iec61937DtsBurst burst;
    for (const auto& core : truth) {
        dts_ld::DtsCoreFrame fr;
        fr.valid = true;
        fr.pcm_samples = 512;
        fr.sample_rate = 44100;
        fr.core_bytes = core;
        dts_ld::pack_iec61937_dts(fr, burst);
        assert(!burst.is_pause);
        assert(burst.frames.size() == 512);
        for (const auto& s : burst.frames) {
            assert(s.good == 3);
            const uint16_t l = uint16_t(s.left);
            const uint16_t r = uint16_t(s.right);
            packed_all.push_back(uint8_t(l & 0xFFu));
            packed_all.push_back(uint8_t(l >> 8));
            packed_all.push_back(uint8_t(r & 0xFFu));
            packed_all.push_back(uint8_t(r >> 8));
        }
    }
    assert(packed_all.size() == ref_spdif.size());
    for (size_t i = 0; i < ref_spdif.size(); ++i) {
        if (packed_all[i] != ref_spdif[i]) {
            std::cerr << "IEC 61937-5 mismatch at byte " << i
                      << ": got 0x" << std::hex << int(packed_all[i])
                      << " ref 0x" << int(ref_spdif[i]) << std::dec << "\n";
            assert(false);
        }
    }

    // Pause burst verification
    dts_ld::DtsCoreFrame bad{};
    bad.valid = false;
    bad.pcm_samples = 512;
    dts_ld::pack_iec61937_dts(bad, burst);
    assert(burst.is_pause && burst.frames.size() == 512);
    assert(uint16_t(burst.frames[0].left) == 0xF872u);
    assert(uint16_t(burst.frames[0].right) == 0x4E1Fu);
    assert(uint16_t(burst.frames[1].left) == 0x0003u);
    assert(uint16_t(burst.frames[1].right) == 0x0020u);
    for (size_t i = 2; i < 512; ++i) {
        assert(burst.frames[i].left == 0 && burst.frames[i].right == 0 && burst.frames[i].good == 3);
    }

    std::cout << "[PASS] IEC 61937-5 Type 11 exact byte-for-byte match vs ffmpeg -f spdif ("
              << ref_spdif.size() << " bytes across " << truth.size() << " bursts) + Pause burst\n";
}

void test_libdca_downmix(const std::vector<std::vector<uint8_t>>& truth) {
    dts_ld::DtsPcmDecoder dec(false, false);
    std::vector<int16_t> stereo;
    stereo.reserve(truth.size() * 512 * 2);

    dts_ld::StereoPcmFrame pcm;
    for (const auto& core : truth) {
        dts_ld::DtsCoreFrame fr;
        fr.valid = true;
        fr.pcm_samples = 512;
        fr.sample_rate = 44100;
        fr.core_bytes = core;
        bool ok = dec.decode(fr, pcm);
        assert(ok && pcm.valid);
        assert(pcm.sample_rate == 44100);
        assert(pcm.pcm_samples == 512);
        assert(pcm.interleaved.size() == 512 * 2);
        stereo.insert(stereo.end(), pcm.interleaved.begin(), pcm.interleaved.end());
    }

    // Source tones: FL=997 Hz, FR=1499 Hz, C=503 Hz, LFE=83 Hz, SL=1999 Hz, SR=2477 Hz
    const double l_997 = goertzel_mag(stereo, 0, 997.0, 44100.0);
    const double r_997 = goertzel_mag(stereo, 1, 997.0, 44100.0);
    const double l_1499 = goertzel_mag(stereo, 0, 1499.0, 44100.0);
    const double r_1499 = goertzel_mag(stereo, 1, 1499.0, 44100.0);
    const double l_503 = goertzel_mag(stereo, 0, 503.0, 44100.0);
    const double r_503 = goertzel_mag(stereo, 1, 503.0, 44100.0);

    assert(l_997 > 0.05 && l_997 > r_997 * 10.0);
    assert(r_1499 > 0.05 && r_1499 > l_1499 * 10.0);
    assert(l_503 > 0.03 && r_503 > 0.03);
    std::cout << "[PASS] libdca 5.1 -> 2.0 44.1 kHz stereo downmix (" << truth.size()
              << " frames): FL997 L=" << l_997 << "/R=" << r_997
              << " FR1499 L=" << l_1499 << "/R=" << r_1499
              << " C503 L=" << l_503 << "/R=" << r_503 << "\n";
}

void test_negative_controls() {
    size_t emitted = 0;
    dts_ld::DtsStreamExtractor ext([&](const dts_ld::DtsCoreFrame&) { ++emitted; });
    // 2 seconds of music-like multi-tone stereo LPCM
    std::vector<int16_t> music(44100 * 2 * 2);
    for (size_t i = 0; i < 44100 * 2; ++i) {
        double t = double(i) / 44100.0;
        double l = 0.5 * std::sin(2.0 * M_PI * 440.0 * t) + 0.3 * std::sin(2.0 * M_PI * 1320.0 * t);
        double r = 0.5 * std::sin(2.0 * M_PI * 554.37 * t) + 0.3 * std::sin(2.0 * M_PI * 880.0 * t);
        music[i * 2 + 0] = int16_t(l * 28000.0);
        music[i * 2 + 1] = int16_t(r * 28000.0);
    }
    ext.push_efm_samples(music.data(), nullptr, 44100 * 2);
    assert(emitted == 0 && !ext.stats().locked);

    // 2 seconds of full-scale PRNG white noise
    std::mt19937 rng(0xD7512345u);
    std::uniform_int_distribution<int> dist(-32768, 32767);
    std::vector<int16_t> noise(44100 * 2 * 2);
    for (auto& s : noise) s = int16_t(dist(rng));
    ext.push_efm_samples(noise.data(), nullptr, 44100 * 2);
    assert(emitted == 0 && !ext.stats().locked);
    std::cout << "[PASS] Negative controls (2s music LPCM + 2s PRNG noise): 0 false locks\n";
}

void test_circ_errors_and_dropout_flywheel(const std::vector<std::vector<uint8_t>>& truth) {
    // Build 40-frame 14-bit LE stream
    assert(truth.size() >= 40);
    std::vector<int16_t> pcm;
    std::vector<uint8_t> qual;
    for (size_t f = 0; f < 40; ++f) {
        auto words = dts_ld::pack_bytes_to_14bit_le(truth[f].data(), truth[f].size(), 1024);
        std::vector<uint8_t> q(1024, 0);
        if (f == 10) {
            // Single CIRC uncorrectable word -> frame must be rejected (valid=false), stay locked!
            q[500] = 1;
        } else if (f == 15 || f == 16) {
            // 2-frame syncword wipeout -> flywheel must hold lock and recover cleanly at f=17!
            words[0] = 0;
            words[1] = 0;
        } else if (f >= 25 && f <= 29) {
            // 5-frame sustained wipeout -> must unlock cleanly and re-lock at f=30!
            std::fill(words.begin(), words.end(), int16_t(0));
        }
        pcm.insert(pcm.end(), words.begin(), words.end());
        qual.insert(qual.end(), q.begin(), q.end());
    }

    std::vector<dts_ld::DtsCoreFrame> got;
    dts_ld::DtsStreamExtractor ext([&](const dts_ld::DtsCoreFrame& fr) { got.push_back(fr); });
    ext.push_efm_samples(pcm.data(), qual.data(), pcm.size() / 2);

    // Frames 0..9: valid; 10: invalid (CIRC); 11..14: valid; 15..16: invalid (flywheel);
    // 17..24: valid; 25..28: 4 misses -> unlock; 30..39: re-locked & valid!
    assert(ext.stats().bad_quality_frames == 1);
    assert(ext.stats().sync_losses == 1);
    assert(ext.stats().locked);
    assert(got[10].valid == false);
    assert(got[11].valid == true && got[11].core_bytes == truth[11]);
    assert(got[15].valid == false && got[16].valid == false);
    assert(got[17].valid == true && got[17].core_bytes == truth[17]);
    assert(got.back().valid == true && got.back().core_bytes == truth[39]);
    std::cout << "[PASS] CIRC error rejection (1) + 2-frame flywheel + 5-frame unlock/re-lock\n";
}

struct MockReturnIo {
    uint32_t word27 = 0x414D0000u;
    uint32_t seq = 1;
    uint32_t read(unsigned a) const {
        if (a == 0) return 0x41435431u;
        if (a == 1) return 16u;
        if (a == 11) return seq;
        if (a == 15) return 0x4153AC44u;
        if (a == 16) return 0x50434D31u;
        if (a == 17) return 16u;
        if (a == 27) return word27;
        return 0u;
    }
    void write(unsigned a, uint32_t) { if (a == 0) ++seq; }
    template<class Fn> void wait(Fn&& fn) { assert(fn()); }
    void packet(uint64_t, uint64_t, uint32_t, const audio_return::Sample*, unsigned) {}
};

void test_writer_fail_closed() {
    MockReturnIo io;
    audio_return::Writer<MockReturnIo> writer(io);
    audio_stream::ReturnFormat iec;
    iec.source = audio_stream::Source::dts;
    iec.payload = audio_stream::Payload::iec61937_dts;
    iec.rate = 44100;
    for (uint32_t bad_w27 : {0x414D0000u, 0x414D000Fu, 0x414D0002u, 0x414D001Au, 0x00000000u}) {
        io.word27 = bad_w27;
        bool threw = false;
        try { writer.begin(1, 0, iec, true); } catch (const std::runtime_error&) { threw = true; }
        assert(threw);
    }
    // Must accept when word 27 confirms req=2, applied=2, busy=0 (0x414D000A)
    io.word27 = 0x414D000Au;
    writer.begin(1, 0, iec, true);
    writer.stop();
    std::cout << "[PASS] Fail-closed audio_return::Writer::begin word-27 check (0x414D000A)\n";
}

void test_legacy_14bit_fsize_quirk(const std::vector<std::vector<uint8_t>>& truth) {
    // Legacy 1997-1999 14-bit DTS LaserDiscs (FSIZE+1 = 2013 or 2048 stored in header for a
    // 1024-word / 1792-byte repacked 512-sample frame) must lock, extract, pack IEC 61937-5,
    // and decode 5.1->2.0 PCM cleanly without rejecting needed_words > stride_words.
    assert(truth.size() >= 6);
    std::vector<int16_t> pcm;
    for (size_t f = 0; f < 6; ++f) {
        auto patched = truth[f];
        assert(patched.size() == 1792);
        const uint16_t quirk_fsize_m1 = (f < 3) ? 2012u : 2047u; // FSIZE+1 = 2013 and 2048
        patched[5] = uint8_t((patched[5] & 0xFCu) | ((quirk_fsize_m1 >> 12) & 0x03u));
        patched[6] = uint8_t((quirk_fsize_m1 >> 4) & 0xFFu);
        patched[7] = uint8_t((patched[7] & 0x0Fu) | ((quirk_fsize_m1 & 0x0Fu) << 4));
        auto words = dts_ld::pack_bytes_to_14bit_le(patched.data(), patched.size(), 1024);
        pcm.insert(pcm.end(), words.begin(), words.end());
    }

    std::vector<dts_ld::DtsCoreFrame> got;
    dts_ld::DtsStreamExtractor ext([&](const dts_ld::DtsCoreFrame& fr) { got.push_back(fr); });
    ext.push_efm_samples(pcm.data(), nullptr, pcm.size() / 2);
    assert(ext.stats().locked && got.size() == 6);

    dts_ld::DtsPcmDecoder dec(false, false);
    dts_ld::Iec61937DtsBurst burst;
    dts_ld::StereoPcmFrame out_pcm;
    for (size_t i = 0; i < got.size(); ++i) {
        assert(got[i].valid && got[i].core_bytes.size() == 1792);
        dts_ld::pack_iec61937_dts(got[i], burst);
        assert(!burst.is_pause && burst.frames.size() == 512);
        assert(dec.decode(got[i], out_pcm) && out_pcm.valid && out_pcm.pcm_samples == 512);
    }
    std::cout << "[PASS] Legacy 1997-1999 14-bit DTS-LD FSIZE quirk (2013/2048 -> 1792 clamp + IEC + libdca)\n";
}

} // namespace

int main(int argc, char** argv) {
    if (argc < 3) {
        std::cerr << "usage: test_dts_ld <test_51_44k.dts> <ref_spdif.bin>\n";
        return 2;
    }
    auto raw = read_file_bytes(argv[1]);
    auto ref_spdif = read_file_bytes(argv[2]);
    auto truth = split_dts_frames(raw);
    std::cout << "Loaded " << truth.size() << " verified 44.1 kHz 5.1 DTS frames ("
              << raw.size() << " bytes)\n";

    test_wire_format("14-bit LE (DTS-LD)", dts_ld::WireFormat::bits14_le, truth);
    test_wire_format("14-bit BE", dts_ld::WireFormat::bits14_be, truth);
    test_wire_format("16-bit BE", dts_ld::WireFormat::bits16_be, truth);
    test_wire_format("16-bit LE", dts_ld::WireFormat::bits16_le, truth);
    test_iec61937_vs_ffmpeg(truth, ref_spdif);
    test_libdca_downmix(truth);
    test_negative_controls();
    test_circ_errors_and_dropout_flywheel(truth);
    test_writer_fail_closed();
    test_legacy_14bit_fsize_quirk(truth);

    std::cout << "ALL DTS-LD SYNC + REPACK + IEC 61937-5 + LIBDCA 5.1->2.0 TESTS PASS\n";
    return 0;
}
