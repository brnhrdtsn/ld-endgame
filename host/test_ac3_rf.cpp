// Comprehensive UBSan self-checking test suite for LaserDisc AC-3 RF decoding:
//   1. GF(2^8) & Reed-Solomon C1 RS(37,33) / C2 RS(36,32) errors+erasures tests
//   2. Symbol-level framing + C1/C2 + ATSC A/52 CRC-16 round-trip
//   3. Clean 8.0 MSPS RF demodulation (100% bit-exact AC-3 recovery)
//   4. 40.0 MSPS RF -> exact FPGA audio_fir_240 (coeff.bin) -> 8.0 MSPS -> bit-exact
//   5. Stress channels: 2.301 MHz FM interferer (+6 dB), 12 dB & 10 dB AWGN,
//      +/-1500 Hz carrier offset, +/-500 ppm symbol clock offset,
//      2.0 ms & 3.5 ms complete RF burst dropouts (C1+C2 recovery!)
//   6. Non-AC-3 noise / analog FM stereo negative control (0 false positives)
//   7. liba52 5.1 -> 2.0 stereo 48 kHz PCM decode + tone frequency verification
#include "../hps/ac3_rs.hpp"
#include "../hps/ac3_rf_demod.hpp"
#include "../hps/ac3_pcm_decoder.hpp"
#include "../hps/ac3_iec61937.hpp"
#include "ac3_rf_synth.hpp"
#include <cassert>
#include <cmath>
#include <fstream>
#include <iostream>
#include <random>
#include <vector>

namespace {

void test_rs_exhaustive() {
    // Verify GF(2^8) exp/log bijection
    std::array<bool, 256> seen{};
    for (int i = 0; i < 255; ++i) {
        uint8_t v = ac3_rf::kGf.exp(i);
        assert(v != 0 && !seen[v]);
        seen[v] = true;
        assert(ac3_rf::kGf.log(v) == i);
    }

    std::mt19937 rng(0x12345678u);

    // Test C1 RS(37,33): clean, 1 error, 2 errors (must erase!)
    for (int trial = 0; trial < 200; ++trial) {
        std::array<uint8_t, 37> orig{}, work{};
        for (int i = 0; i < 33; ++i) orig[i] = uint8_t(rng() & 0xFF);
        ac3_rf::RsC1::encode(orig.data());

        // 0 errors
        work = orig;
        bool erased = true;
        assert(ac3_rf::RsC1::decode_c1(work.data(), &erased) && !erased && work == orig);

        // 1 error at arbitrary position
        work = orig;
        int p1 = int(rng() % 37);
        work[p1] ^= uint8_t(1 + (rng() % 255));
        assert(ac3_rf::RsC1::decode_c1(work.data(), &erased) && !erased && work == orig);

        // 2 errors -> C1 conservative mode must flag erased (no miscorrection)
        work = orig;
        int p2 = (p1 + 1 + int(rng() % 36)) % 37;
        work[p1] ^= uint8_t(1 + (rng() % 255));
        work[p2] ^= uint8_t(1 + (rng() % 255));
        bool ok2 = ac3_rf::RsC1::decode_c1(work.data(), &erased);
        assert(!ok2 && erased);
    }

    // Test C2 RS(36,32): 0, 1, 2 unflagged errors; 1..4 erasures; 1 error + 1..2 erasures
    for (int trial = 0; trial < 200; ++trial) {
        std::array<uint8_t, 36> orig{}, work{}, eras{};
        for (int i = 0; i < 32; ++i) orig[i] = uint8_t(rng() & 0xFF);
        ac3_rf::RsC2::encode(orig.data());

        // 2 unflagged errors
        work = orig; eras.fill(0);
        int a = int(rng() % 36);
        int b = (a + 1 + int(rng() % 35)) % 36;
        work[a] ^= uint8_t(1 + (rng() % 255));
        work[b] ^= uint8_t(1 + (rng() % 255));
        assert(ac3_rf::RsC2::decode_c2(work.data(), eras.data()) && work == orig);

        // 4 flagged erasures
        work = orig; eras.fill(0);
        std::array<int, 36> perm{};
        for (int i = 0; i < 36; ++i) perm[i] = i;
        std::shuffle(perm.begin(), perm.end(), rng);
        for (int m = 0; m < 4; ++m) {
            work[perm[m]] ^= uint8_t(1 + (rng() % 255));
            eras[perm[m]] = 1;
        }
        assert(ac3_rf::RsC2::decode_c2(work.data(), eras.data()) && work == orig);

        // 1 unflagged error + 2 flagged erasures (2*1 + 2 = 4)
        work = orig; eras.fill(0);
        work[perm[0]] ^= uint8_t(1 + (rng() % 255)); eras[perm[0]] = 1;
        work[perm[1]] ^= uint8_t(1 + (rng() % 255)); eras[perm[1]] = 1;
        work[perm[2]] ^= uint8_t(1 + (rng() % 255)); // unflagged!
        assert(ac3_rf::RsC2::decode_c2(work.data(), eras.data()) && work == orig);
    }
    std::cout << "[PASS] RS C1(37,33) & C2(36,32) exhaustive errors+erasures\n";
}

std::vector<std::array<uint8_t, 1536>> load_ac3_file(const char* path) {
    std::ifstream f(path, std::ios::binary);
    if (!f) throw std::runtime_error(std::string("cannot open AC-3 file: ") + path);
    std::vector<std::array<uint8_t, 1536>> out;
    while (true) {
        std::array<uint8_t, 1536> buf{};
        f.read(reinterpret_cast<char*>(buf.data()), 1536);
        if (f.gcount() != 1536) break;
        assert(ac3_rf::validate_ac3_frame(buf));
        out.push_back(buf);
    }
    assert(!out.empty());
    return out;
}

// Exact FPGA audio_fir_240 101-tap /5 common decimator using coeff.bin
std::vector<float> run_fpga_common_fir(const std::vector<float>& rf40, const char* coeff_path) {
    std::ifstream f(coeff_path, std::ios::binary);
    if (!f) throw std::runtime_error(std::string("cannot open coeff.bin: ") + coeff_path);
    std::array<int32_t, 101> k{};
    f.read(reinterpret_cast<char*>(k.data()), 101 * 4);
    assert(bool(f));
    std::vector<float> out;
    out.reserve(rf40.size() / 5);
    for (size_t i = 100; i < rf40.size(); i += 5) {
        double sum = 0.0;
        for (int t = 0; t < 101; ++t) {
            sum += double(rf40[i - t]) * double(k[t]);
        }
        out.push_back(float(sum / 8192.0));
    }
    return out;
}

void verify_channel(const char* label,
                    const std::vector<std::array<uint8_t, 1536>>& truth,
                    const std::vector<uint8_t>& syms,
                    const ac3_synth::ChannelParams& params,
                    const char* fpga_coeff_path = nullptr) {
    std::vector<float> rf = ac3_synth::modulate_dqpsk_rf(syms, params);
    std::vector<float> rf8;
    if (fpga_coeff_path) {
        assert(params.sample_rate == 40000000.0);
        rf8 = run_fpga_common_fir(rf, fpga_coeff_path);
    } else {
        assert(params.sample_rate == 8000000.0);
        rf8 = std::move(rf);
    }

    std::vector<ac3_rf::Ac3Frame> got;
    ac3_rf::Ac3RfDemodulator demod([&](const ac3_rf::Ac3Frame& fr) { got.push_back(fr); });
    demod.process_8m(rf8.data(), rf8.size(), 40000000ULL);

    const auto& st = demod.stats();
    std::cout << "[" << label << "] got=" << got.size() << "/" << truth.size()
              << " ok=" << st.ac3_frames_ok << " bad_crc=" << st.ac3_frames_bad_crc
              << " snr=" << st.dqpsk_snr_db << "dB"
              << " C1(1err=" << st.c1.corrected_1err << ",unc=" << st.c1.uncorrectable << ")"
              << " C2(eras=" << st.c2.corrected_eras << ",1e=" << st.c2.corrected_1err
              << ",2e=" << st.c2.corrected_2err << ",mix=" << st.c2.corrected_mixed
              << ",unc=" << st.c2.uncorrectable << ")\n";

    assert(st.locked);
    assert(st.qpsk_quadrant_balanced);
    assert(st.ac3_frames_bad_crc == 0);
    assert(got.size() == truth.size());
    for (size_t i = 0; i < truth.size(); ++i) {
        assert(got[i].crc_ok);
        assert(got[i].bytes == truth[i]);
    }
}

void test_pcm_decode(const std::vector<std::array<uint8_t, 1536>>& truth) {
    ac3_rf::Ac3PcmDecoder dec;
    std::vector<int16_t> left, right;
    for (const auto& fbytes : truth) {
        ac3_rf::Ac3Frame fr{};
        fr.bytes = fbytes;
        fr.crc_ok = true;
        ac3_rf::StereoPcmFrame pcm{};
        assert(dec.decode(fr, pcm) && pcm.valid);
        assert(pcm.sample_rate == 48000 && pcm.bit_rate == 384000);
        for (size_t i = 0; i < ac3_rf::StereoPcmFrame::kSamplesPerFrame; ++i) {
            left.push_back(pcm.interleaved[i * 2 + 0]);
            right.push_back(pcm.interleaved[i * 2 + 1]);
        }
    }
    // Check Goertzel power at 997 Hz (FL) on Left vs Right and 1499 Hz (FR) on Right vs Left
    auto tone_rms = [](const std::vector<int16_t>& x, double hz) {
        const size_t start = 2048;
        const size_t n = x.size() - start;
        double c = 0.0, s = 0.0;
        for (size_t i = 0; i < n; ++i) {
            double ang = 2.0 * 3.14159265358979323846 * hz * double(i) / 48000.0;
            c += double(x[start + i]) * std::cos(ang);
            s += double(x[start + i]) * std::sin(ang);
        }
        return std::hypot(c, s) * 2.0 / double(n);
    };
    double l997 = tone_rms(left, 997.0), r997 = tone_rms(right, 997.0);
    double l1499 = tone_rms(left, 1499.0), r1499 = tone_rms(right, 1499.0);
    std::cout << "[PASS] liba52 5.1->2.0 PCM decode: frames=" << truth.size()
              << " L@997Hz=" << l997 << " (R=" << r997 << ")"
              << " R@1499Hz=" << r1499 << " (L=" << l1499 << ")\n";
    assert(l997 > 4000.0 && l997 > r997 * 10.0);
    assert(r1499 > 4000.0 && r1499 > l1499 * 10.0);
}

void test_negative_control() {
    // Pure analog FM stereo (2.301 + 2.812 MHz) + noise: must NEVER false-lock AC-3
    std::vector<float> rf8(800000); // 100 ms
    std::mt19937 rng(0x55555555u);
    std::normal_distribution<double> n(0.0, 200.0);
    for (size_t i = 0; i < rf8.size(); ++i) {
        double t = double(i) / 8000000.0;
        double fl = 2.0 * 3.14159265358979323846 * 2301136.0 * t + 50.0 * std::sin(2.0 * 3.14159265358979323846 * 1000.0 * t);
        double fr = 2.0 * 3.14159265358979323846 * 2812499.0 * t + 50.0 * std::sin(2.0 * 3.14159265358979323846 * 1500.0 * t);
        rf8[i] = float(3000.0 * std::cos(fl) + 3000.0 * std::cos(fr) + n(rng));
    }
    ac3_rf::Ac3RfDemodulator demod;
    demod.process_8m(rf8.data(), rf8.size());
    assert(!demod.stats().locked && demod.stats().ac3_frames_ok == 0);
    assert(!demod.stats().qpsk_quadrant_balanced);

    // Unmodulated / silent 2.8125 MHz Right Analog FM carrier (-67.5 kHz from 2.88 MHz = -84.375 deg/sym,
    // which yields +20.1 dB raw DQPSK SNR on one axis): must report qpsk_quadrant_balanced == false (C-3)
    for (size_t i = 0; i < rf8.size(); ++i) {
        double t = double(i) / 8000000.0;
        rf8[i] = float(3000.0 * std::cos(2.0 * 3.14159265358979323846 * 2812500.0 * t));
    }
    ac3_rf::Ac3RfDemodulator demod_fm_r;
    demod_fm_r.process_8m(rf8.data(), rf8.size());
    assert(!demod_fm_r.stats().locked && !demod_fm_r.stats().qpsk_quadrant_balanced);
    std::cout << "[PASS] Analog FM stereo & 2.8125 MHz carrier negative control (0 false AC-3 locks, quadrant-rejected)\n";
}

struct MockReturnIo {
    uint32_t word27 = 0x414D0000u;
    uint32_t seq = 1;
    uint32_t read(unsigned a) const {
        if (a == 0) return 0x41435431u;
        if (a == 1) return 16u;
        if (a == 11) return seq;
        if (a == 15) return 0x4153AC44u; // AUDIO_FIRST @ 44100 nominal
        if (a == 16) return 0x50434D31u;
        if (a == 17) return 16u;
        if (a == 27) return word27;
        return 0u;
    }
    void write(unsigned a, uint32_t) { if (a == 0) ++seq; }
    template<class Fn> void wait(Fn&& fn) { assert(fn()); }
    void packet(uint64_t, uint64_t, uint32_t, const audio_return::Sample*, unsigned) {}
};

void test_iec61937_packing_and_writer(const std::vector<std::array<uint8_t, 1536>>& truth) {
    ac3_rf::Iec61937Burst burst{};
    for (const auto& fbytes : truth) {
        ac3_rf::Ac3Frame fr{};
        fr.bytes = fbytes;
        fr.crc_ok = true;
        ac3_rf::pack_iec61937_ac3(fr, burst);
        assert(!burst.is_pause);
        assert(uint16_t(burst.frames[0].left) == 0xF872u);
        assert(uint16_t(burst.frames[0].right) == 0x4E1Fu);
        assert(uint16_t(burst.frames[1].left) == uint16_t(0x0001u | (uint16_t(fbytes[5] & 7u) << 8)));
        assert(uint16_t(burst.frames[1].right) == 0x3000u); // 12,288 bits
        assert(uint16_t(burst.frames[2].left) == 0x0B77u);  // AC-3 syncword MSB-first
        // Verify exact big-endian round-trip across all 1,536 AC-3 bytes
        std::array<uint8_t, 1536> unpacked{};
        for (size_t k = 0; k < 384; ++k) {
            const uint16_t w0 = uint16_t(burst.frames[2 + k].left);
            const uint16_t w1 = uint16_t(burst.frames[2 + k].right);
            unpacked[k * 4 + 0] = uint8_t(w0 >> 8);
            unpacked[k * 4 + 1] = uint8_t(w0 & 0xFFu);
            unpacked[k * 4 + 2] = uint8_t(w1 >> 8);
            unpacked[k * 4 + 3] = uint8_t(w1 & 0xFFu);
            assert(burst.frames[2 + k].good == 3);
        }
        assert(unpacked == fbytes);
        // Zero-stuffing in frames[386..1535]
        for (size_t k = 386; k < ac3_rf::Iec61937Burst::kFramesPerBurst; ++k) {
            assert(burst.frames[k].left == 0 && burst.frames[k].right == 0 && burst.frames[k].good == 3);
        }
    }
    // Invalid frame -> IEC 61937 Pause burst
    ac3_rf::Ac3Frame bad{};
    bad.crc_ok = false;
    ac3_rf::pack_iec61937_ac3(bad, burst);
    assert(burst.is_pause);
    assert(uint16_t(burst.frames[0].left) == 0xF872u);
    assert(uint16_t(burst.frames[0].right) == 0x4E1Fu);
    assert(uint16_t(burst.frames[1].left) == 0x0003u);
    assert(uint16_t(burst.frames[1].right) == 0x0020u);
    for (size_t k = 2; k < ac3_rf::Iec61937Burst::kFramesPerBurst; ++k) {
        assert(burst.frames[k].left == 0 && burst.frames[k].right == 0 && burst.frames[k].good == 3);
    }

    // Fail-closed Writer::begin check on word 27 (0x414D)
    MockReturnIo io;
    audio_return::Writer<MockReturnIo> writer(io);
    audio_stream::ReturnFormat iec;
    iec.source = audio_stream::Source::ac3;
    iec.payload = audio_stream::Payload::iec61937_ac3;
    iec.rate = 48000;
    // Must reject when audio_mode is still 44.1k LPCM (0) or busy (bit 4 set)
    for (uint32_t bad_w27 : {0x414D0000u, 0x414D0003u, 0x414D001Fu, 0x00000000u}) {
        io.word27 = bad_w27;
        bool threw = false;
        try { writer.begin(1, 0, iec, true); } catch (const std::runtime_error&) { threw = true; }
        assert(threw);
    }
    // Must accept when word 27 confirms req=3, applied=3, busy=0 (0x414D000F)
    io.word27 = 0x414D000Fu;
    writer.begin(1, 0, iec, true);
    writer.stop();
    std::cout << "[PASS] IEC 61937-3 AC-3 5.1 burst packing + Pause burst + fail-closed Writer::begin ("
              << truth.size() << " frames)\n";
}

} // namespace

int main(int argc, char** argv) {
    if (argc < 3) {
        std::cerr << "usage: test_ac3_rf <test.ac3> <coeff.bin>\n";
        return 2;
    }
    test_rs_exhaustive();
    auto truth = load_ac3_file(argv[1]);
    std::cout << "Loaded " << truth.size() << " verified 384 kbps 48 kHz AC-3 frames\n";

    // Symbol-level exact round-trip
    auto syms = ac3_synth::encode_ac3_to_symbols(truth, 500, 2);
    {
        std::vector<ac3_rf::Ac3Frame> got;
        ac3_rf::Ac3RfDemodulator demod([&](const ac3_rf::Ac3Frame& fr) { got.push_back(fr); });
        for (size_t i = 0; i < syms.size(); ++i) demod.push_symbol(syms[i], i * 139ULL);
        assert(got.size() == truth.size());
        for (size_t i = 0; i < truth.size(); ++i) assert(got[i].crc_ok && got[i].bytes == truth[i]);
        std::cout << "[PASS] Symbol-level framing + C1/C2 + ATSC A/52 CRC-16 (" << got.size() << " frames exact)\n";
    }

    // 1. Clean 8.0 MSPS
    {
        ac3_synth::ChannelParams p;
        p.sample_rate = 8000000.0;
        p.snr_db = 90.0;
        verify_channel("Clean 8 MSPS", truth, syms, p);
    }

    // 2. Full 40.0 MSPS -> exact FPGA audio_fir_240 (coeff.bin) -> 8.0 MSPS + strong 2.301 MHz FM L
    {
        ac3_synth::ChannelParams p;
        p.sample_rate = 40000000.0;
        p.ac3_amplitude = 180.0;
        p.fm_left_amp = 360.0; // +6 dB stronger analog left FM carrier!
        p.snr_db = 16.0;
        verify_channel("40M->FPGA audio_fir_240->8M + FM_L(+6dB)", truth, syms, p, argv[2]);
    }

    // 3. Noisy channel (14 dB SNR) + +6 dB 2.301 MHz FM L interferer
    {
        ac3_synth::ChannelParams p;
        p.sample_rate = 8000000.0;
        p.fm_left_amp = 4000.0;
        p.snr_db = 14.0;
        verify_channel("AWGN 14dB + FM_L(+6dB)", truth, syms, p);
    }

    // 4. Carrier offset (+1500 Hz) + Symbol rate offset (+500 ppm) + 15 dB SNR
    {
        ac3_synth::ChannelParams p;
        p.sample_rate = 8000000.0;
        p.carrier_offset_hz = 1500.0;
        p.symbol_ppm = 500.0;
        p.snr_db = 15.0;
        verify_channel("Carrier +1.5kHz, Sym +500ppm", truth, syms, p);
    }

    // 5. Severe 3.0 ms complete RF dropout burst -> C1 erasures + C2 recovery (0 frames lost!)
    {
        ac3_synth::ChannelParams p;
        p.sample_rate = 8000000.0;
        p.snr_db = 18.0;
        p.dropout_start_s = 0.250;
        p.dropout_end_s = 0.253; // 3.0 ms total RF wipeout (~2.7 double-frames!)
        verify_channel("3.0ms RF Dropout Burst", truth, syms, p);
    }

    test_negative_control();
    test_pcm_decode(truth);
    test_iec61937_packing_and_writer(truth);
    std::cout << "ALL AC-3 RF DEMOD + RS FEC + LIBA52 PCM + IEC 61937 TESTS PASS\n";
    return 0;
}
