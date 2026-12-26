// Continuous NTSC LaserDisc AC-3 RF (2.88 MHz QPSK) from ASH1 8.0 MSPS DMA to:
//   - 2.0 stereo HDMI LPCM (48 kHz liba52 -> 44.1 kHz polyphase) [default], OR
//   - 5.1 IEC 61937 AC-3 bitstream passthrough at 48 kHz (ENDGAME_AC3_OUTPUT=bitstream).
#include "../hps/ac3_rf_demod.hpp"
#include "../hps/ac3_pcm_decoder.hpp"
#include "../hps/ac3_iec61937.hpp"
#include "../hps/analog_timed_batch.hpp"
#include "../hps/analog_live_resampler.hpp"
#include "../hps/audio_live_telemetry.hpp"
#include "../hps/linux/analog_dma_uapi.h"
#include "rf_source_guard.hpp"
#include "adc_track_evidence.hpp"
#include "analog_audio_first.hpp"
#include "analog_dma_buffer.hpp"
#include "audio_return_device.hpp"
#include <algorithm>
#include <array>
#include <chrono>
#include <csignal>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <memory>
#include <sched.h>
#include <stdexcept>
#include <string_view>
#include <sys/ioctl.h>
#include <system_error>
#include <unistd.h>

using Clock = std::chrono::steady_clock;

static volatile std::sig_atomic_t stopping = 0;
static void request_stop(int) { stopping = 1; }

static void pin_cpu(int cpu) {
    if (cpu < 0) return;
    cpu_set_t set;
    CPU_ZERO(&set);
    CPU_SET(cpu, &set);
    if (sched_setaffinity(0, sizeof(set), &set))
        throw std::system_error(errno, std::generic_category(), "sched_setaffinity");
}

struct DmaDevice {
    int fd = open("/dev/endgame-analog-dma", O_RDWR | O_CLOEXEC | O_NOFOLLOW);
    DmaDevice() {
        if (fd < 0) throw std::system_error(errno, std::generic_category(), "open analog DMA");
    }
    ~DmaDevice() { close(fd); }
};

// Fixed-capacity 48 kHz stereo PCM ring decoupling 32 ms (1536-sample) AC-3
// bursts from the continuous 44.0979 kHz HDMI output clock.
class StereoRing {
    static constexpr size_t kCap = 16384; // ~341 ms @ 48 kHz
    struct Frame { int16_t l = 0, r = 0; uint8_t good = 0; };
    std::array<Frame, kCap> buf_{};
    size_t rd_ = 0, size_ = 0;
    bool primed_ = false;
    static constexpr size_t kPrimeTarget = 3072; // 64 ms (2 AC-3 frames)
    static constexpr size_t kHighWater = 9216;   // 192 ms trim guard

public:
    uint64_t overflows = 0, underflows = 0;

    size_t size() const { return size_; }

    void push_frame(const ac3_rf::StereoPcmFrame& f) {
        const uint8_t g = f.valid ? 3u : 0u;
        for (size_t i = 0; i < ac3_rf::StereoPcmFrame::kSamplesPerFrame; ++i) {
            if (size_ == kCap) {
                rd_ = (rd_ + 1) % kCap;
                --size_;
                ++overflows;
            }
            buf_[(rd_ + size_) % kCap] = {f.interleaved[i * 2 + 0], f.interleaved[i * 2 + 1], g};
            ++size_;
        }
        if (!primed_ && size_ >= kPrimeTarget) primed_ = true;
        // Gently shed 1 sample if spindle runs fast and buffer creeps above high water
        if (size_ > kHighWater) {
            rd_ = (rd_ + 1) % kCap;
            --size_;
        }
    }

    audio_tbc::PCM pop() {
        if (!primed_ || size_ == 0) {
            if (primed_) {
                primed_ = false;
                ++underflows;
            }
            return {0, 0, 0};
        }
        auto f = buf_[rd_];
        rd_ = (rd_ + 1) % kCap;
        --size_;
        return {f.l, f.r, f.good};
    }
};

// Exact board-clock-matched 48 kHz -> 44.097900390625 kHz HDMI PCM output.
// Uses the exact FPGA 44.1 kHz audio_pll ratio:
//   (48,000 / 44,097.900390625) = (160 * 903,168) / (147 * 903,125) = 9,633,792 / 8,850,625
// so stereo_ring is consumed at true 48,000.000 Hz with zero long-movie lip-sync drift.
class Ac3LivePcm {
    static constexpr uint64_t kStepNum = 9633792ULL;
    static constexpr uint64_t kStepDen = 8850625ULL;
    using Return = audio_return::Writer<AudioReturnDevice>;
    analog_live::Resampler filter_;
    analog_live::ValidHistory validity_;
    audio_live::StereoDelayLine delay_;
    audio_live::TelemetryPublisher& telemetry_;
    AnalogAudioFirst<Return> output_;
    std::array<audio_tbc::PCM, 128> history_{};
    std::array<audio_return::Sample, 256> packet_{};
    uint64_t input_ = 0, position_ = 31, frames_ = 0, frac_num_ = 0;
    unsigned count_ = 0;

public:
    int left_peak = 0, right_peak = 0;
    uint64_t valid = 0;

    Ac3LivePcm(Return& sink, uint64_t epoch, const audio_tbc::Coefficients& table,
               analog_live::Quality quality, int lip_sync_ms,
               audio_live::TelemetryPublisher& tel)
        : filter_(table, quality), delay_(44100, lip_sync_ms, 40), telemetry_(tel),
          output_(sink, epoch, false, [] { pin_cpu(3); }, 5) {}

    void set_lip_sync_ms(int ms) { delay_.set_delay_ms(ms); }
    uint64_t submitted() const { return frames_ - count_; }

    void push_48k(audio_tbc::PCM s) {
        size_t i = input_++ % 64;
        history_[i] = history_[i + 64] = s;
        validity_.push(s.good);
        while (input_ > position_ + 32) {
            uint64_t first = position_ - 31;
            unsigned phase = unsigned((frac_num_ * 147ULL) / kStepDen);
            auto pcm = filter_.sample(phase, history_.data() + first % 64, validity_.mask());
            auto out_s = delay_.process({pcm.left, pcm.right, pcm.good});
            valid += (out_s.good == 3);
            left_peak = std::max(left_peak, std::abs(int(out_s.left)));
            right_peak = std::max(right_peak, std::abs(int(out_s.right)));
            telemetry_.observe_pcm(out_s.left, out_s.right);
            packet_[count_++] = out_s;
            ++frames_;
            if (count_ == packet_.size()) {
                output_.pcm(frames_ - count_, packet_.data(), count_);
                count_ = 0;
            }
            frac_num_ += kStepNum;
            position_ += frac_num_ / kStepDen;
            frac_num_ %= kStepDen;
        }
    }

    void finish() { output_.finish(); }
};

// Frame-aligned IEC 61937 5.1 AC-3 burst ring & direct 48 kHz HDMI streamer.
// Always emits whole 1,536-frame (32 ms) bursts (either valid AC-3 or IEC 61937
// Pause bursts) so AVR sync framing is never split across a burst boundary.
class BitstreamRing {
    static constexpr size_t kCapBursts = 12;     // 384 ms @ 48 kHz
    size_t prime_bursts_ = 2;                    // 64 ms startup cushion (+ lip-sync)
    size_t high_bursts_ = 5;                     // 160 ms trim guard
    size_t pad_pause_bursts_ = 0;                // live delay-increase pause bursts
    std::array<ac3_rf::Iec61937Burst, kCapBursts> q_{};
    size_t rd_ = 0, count_ = 0;
    bool primed_ = false;
    ac3_rf::Iec61937Burst current_{};
    size_t pos_ = ac3_rf::Iec61937Burst::kFramesPerBurst;

public:
    uint64_t overflows = 0, underflows = 0;
    uint64_t data_bursts = 0, pause_bursts = 0;

    void set_lip_sync_ms(int ms) {
        const long delta = std::lround(double(ms) / 32.0);
        prime_bursts_ = size_t(std::clamp<long>(2L + delta, 1L, 7L));
        high_bursts_  = std::min<size_t>(kCapBursts - 1, prime_bursts_ + 3);
        if (primed_) {
            if (count_ < prime_bursts_) {
                pad_pause_bursts_ = prime_bursts_ - count_;
            } else {
                pad_pause_bursts_ = 0;
                while (count_ > prime_bursts_) {
                    rd_ = (rd_ + 1) % kCapBursts;
                    --count_;
                }
            }
        }
    }

    size_t queued_frames() const {
        const size_t rem = (pos_ < ac3_rf::Iec61937Burst::kFramesPerBurst)
                               ? (ac3_rf::Iec61937Burst::kFramesPerBurst - pos_)
                               : 0;
        return count_ * ac3_rf::Iec61937Burst::kFramesPerBurst + rem;
    }

    void push_ac3(const ac3_rf::Ac3Frame& fr) {
        if (count_ == kCapBursts) {
            rd_ = (rd_ + 1) % kCapBursts;
            --count_;
            ++overflows;
        }
        ac3_rf::pack_iec61937_ac3(fr, q_[(rd_ + count_) % kCapBursts]);
        ++count_;
        if (!primed_ && count_ >= prime_bursts_) primed_ = true;
        if (count_ > high_bursts_) {
            rd_ = (rd_ + 1) % kCapBursts;
            --count_;
        }
    }

    audio_return::Sample pop() {
        if (pos_ >= ac3_rf::Iec61937Burst::kFramesPerBurst) {
            if (pad_pause_bursts_ > 0) {
                --pad_pause_bursts_;
                ac3_rf::pack_iec61937_pause(current_);
                ++pause_bursts;
            } else if (primed_ && count_ > 0) {
                current_ = q_[rd_];
                rd_ = (rd_ + 1) % kCapBursts;
                --count_;
                if (current_.is_pause) ++pause_bursts;
                else ++data_bursts;
            } else {
                if (primed_) {
                    primed_ = false;
                    ++underflows;
                }
                ac3_rf::pack_iec61937_pause(current_);
                ++pause_bursts;
            }
            pos_ = 0;
        }
        return current_.frames[pos_++];
    }
};

class Ac3LiveBitstream {
    using Return = audio_return::Writer<AudioReturnDevice>;
    AnalogAudioFirst<Return> output_;
    std::array<audio_return::Sample, 256> packet_{};
    uint64_t frames_ = 0;
    unsigned count_ = 0;

    static audio_stream::ReturnFormat iec_format() {
        audio_stream::ReturnFormat f;
        f.source = audio_stream::Source::ac3;
        f.payload = audio_stream::Payload::iec61937_ac3;
        f.rate = 48000;
        f.channels = 2;
        f.bits = 16;
        return f;
    }

public:
    Ac3LiveBitstream(Return& sink, uint64_t epoch)
        : output_(sink, epoch, false, [] { pin_cpu(3); }, 12, nullptr, iec_format()) {}

    uint64_t submitted() const { return frames_ - count_; }

    void push_48k(audio_return::Sample s) {
        packet_[count_++] = s;
        ++frames_;
        if (count_ == packet_.size()) {
            output_.pcm(frames_ - count_, packet_.data(), count_);
            count_ = 0;
        }
    }

    void finish() { output_.finish(); }
};

int main(int argc, char** argv) {
    try {
        if (argc != 7) {
            throw std::invalid_argument("usage: ac3-adc session epoch origin ready coeff.bin coeff.txt");
        }
        analog_dma_start start{std::stoull(argv[1]), std::stoull(argv[2]), std::stoull(argv[3])};
        std::signal(SIGTERM, request_stop);
        std::signal(SIGINT, request_stop);

        // Load exact 160/147 polyphase resampler table (coeff.txt)
        audio_tbc::Coefficients coeff{};
        std::ifstream file(argv[6]);
        for (auto& phase : coeff)
            for (auto& order : phase)
                for (auto& c : order)
                    if (!(file >> c)) throw std::runtime_error("invalid resampler coefficients");

        const char* rf_mode_env = std::getenv("ENDGAME_RF_MODE");
        const bool stream_mode = rf_mode_env && std::strcmp(rf_mode_env, "stream") == 0;
        if (rf_mode_env && !stream_mode && std::strcmp(rf_mode_env, "adc") != 0) {
            throw std::runtime_error("unknown ENDGAME_RF_MODE");
        }

        const char* out_mode_env = std::getenv("ENDGAME_AC3_OUTPUT");
        const bool bitstream_mode = out_mode_env && std::strcmp(out_mode_env, "bitstream") == 0;
        if (out_mode_env && !bitstream_mode && std::strcmp(out_mode_env, "stereo") != 0) {
            throw std::runtime_error("unknown ENDGAME_AC3_OUTPUT (expected stereo or bitstream)");
        }

        std::ofstream dump_ac3;
        if (const char* dump_path = std::getenv("ENDGAME_AC3_DUMP"); dump_path && *dump_path) {
            dump_ac3.open(dump_path, std::ios::binary);
            if (!dump_ac3) throw std::runtime_error("cannot open ENDGAME_AC3_DUMP");
        }

        pin_cpu(2);

        ac3_rf::Ac3PcmDecoder ac3_dec(/*dolby_downmix=*/false, /*enable_drc=*/false);
        StereoRing stereo_ring;
        BitstreamRing bs_ring;
        ac3_rf::StereoPcmFrame decoded_pcm{};
        uint64_t pcm_frames_decoded = 0;

        ac3_rf::Ac3RfDemodulator demod([&](const ac3_rf::Ac3Frame& fr) {
            if (dump_ac3 && fr.crc_ok) {
                dump_ac3.write(reinterpret_cast<const char*>(fr.bytes.data()),
                               std::streamsize(fr.bytes.size()));
            }
            if (bitstream_mode) {
                bs_ring.push_ac3(fr);
            } else if (ac3_dec.decode(fr, decoded_pcm)) {
                ++pcm_frames_decoded;
                stereo_ring.push_frame(decoded_pcm);
            } else {
                decoded_pcm.valid = false;
                decoded_pcm.interleaved.fill(0);
                stereo_ring.push_frame(decoded_pcm);
            }
        });

        analog_timed::Reader reader;
        AdcTrackEvidence evidence(start.session);
        if (!reader.begin(start.session, start.epoch, start.rf_origin))
            throw std::runtime_error("ac3 ASH1 session begin");

        AudioReturnDevice io;
        RfSourceGuard guard(io);
        guard.off();
        audio_return::Writer<AudioReturnDevice> sink(io);
        const char* setting = std::getenv("ENDGAME_ANALOG_RESAMPLER");
        std::string_view mode = setting ? setting : "best";
        audio_live::LiveControl live_ctrl(-40, 150);
        audio_live::TelemetryPublisher telemetry;
        std::unique_ptr<Ac3LivePcm> pcm_out;
        std::unique_ptr<Ac3LiveBitstream> bs_out;
        if (bitstream_mode) {
            bs_ring.set_lip_sync_ms(live_ctrl.lip_sync_ms);
            bs_out = std::make_unique<Ac3LiveBitstream>(sink, start.epoch);
            std::cerr << "AC-3 RF decoder (5.1 IEC 61937 bitstream passthrough @ 48 kHz), rf_mode: "
                      << (stream_mode ? "stream" : "adc") << '\n';
        } else {
            pcm_out = std::make_unique<Ac3LivePcm>(sink, start.epoch, coeff, analog_live::quality(mode),
                                                   live_ctrl.lip_sync_ms, telemetry);
            std::cerr << "AC-3 RF decoder (2.0 stereo downmix), resampler: " << mode
                      << ", rf_mode: " << (stream_mode ? "stream" : "adc") << '\n';
        }

        DmaDevice dma;
        guard.select(stream_mode ? 2 : 1);
        if (ioctl(dma.fd, ANALOG_DMA_START_TIMED, &start))
            throw std::system_error(errno, std::generic_category(), "start ASH1 DMA");

        auto deadline = Clock::now() + std::chrono::seconds(5);
        while (ioctl(dma.fd, ANALOG_DMA_READY)) {
            if (errno != EAGAIN || Clock::now() > deadline)
                throw std::runtime_error("ASH1 DMA ready timeout");
            usleep(100);
        }
        uint32_t format = 0;
        if (ioctl(dma.fd, ANALOG_DMA_FORMAT, &format) || format != analog_timed::magic)
            throw std::runtime_error("active ASH1 endpoint required");

        if (stream_mode) {
            // In stream mode, publish READY immediately so Ethernet sender can connect
            std::ofstream ready(argv[4]);
            if (!(ready << "READY\n")) throw std::runtime_error("write ac3 ready file");
        }

        bool pinned = false;
        AnalogDmaBuffer queue([&](unsigned char* data) {
            if (stopping) return 0;
            if (!pinned) {
                pin_cpu(1);
                sched_param policy{};
                policy.sched_priority = 10;
                if (sched_setscheduler(0, SCHED_RR, &policy))
                    throw std::runtime_error("DMA reader scheduling");
                pinned = true;
            }
            int n = read(dma.fd, data, 16384);
            if (n < 0 && errno != EAGAIN && errno != EINTR)
                throw std::system_error(errno, std::generic_category(), "analog DMA read");
            return n;
        }, 100);

        // Exact FPGA audio PLL pacing from 8.0 MSPS ASH1 clock:
        // - Stereo 44.1 kHz: pop stereo_ring at true 48,000.000 Hz (3 / 500 of 8.0 MSPS);
        //   Ac3LivePcm resamples 48,000 -> 44,097.900390625 Hz (8,850,625 / 9,633,792).
        // - Bitstream 48 kHz (audio_pll_48k = 50 MHz * 58 / 236 = 12,288,135.593 Hz):
        //     8,000,000 * 725 / 120,832 = 48,000.5296610169 Hz (+11.0 ppm exact)
        const uint64_t pace_num = bitstream_mode ? 725ULL : 3ULL;
        const uint64_t pace_den = bitstream_mode ? 120832ULL : 500ULL;
        uint64_t pace_acc = 0;
        uint64_t rf_sample_index = start.rf_origin;

        std::array<float, 4080> samples_8m{};
        auto audio_cb = [&](const unsigned char* p, size_t n) {
            for (size_t i = 0; i < n; ++i) {
                uint32_t w = analog_wire::get(p + 4 * i, 4);
                int16_t v = int16_t(w & 0xFFFFu);
                bool good = (w & 0x10000u) != 0;
                samples_8m[i] = good ? float(v) : 0.0f;
            }
            demod.process_8m(samples_8m.data(), n, rf_sample_index);
            rf_sample_index += uint64_t(n) * 5ULL;

            for (size_t i = 0; i < n; ++i) {
                pace_acc += pace_num;
                while (pace_acc >= pace_den) {
                    pace_acc -= pace_den;
                    if (bitstream_mode) {
                        bs_out->push_48k(bs_ring.pop());
                    } else {
                        pcm_out->push_48k(stereo_ring.pop());
                    }
                }
            }
        };

        auto progress = Clock::now();
        uint64_t last_ev_ok_frames = 0;
        auto last_ev_ok_time = Clock::now() - std::chrono::seconds(10);
        bool ac3_absent_reported = false;
        bool ac3_locked_reported = false;
        bool ready_written = stream_mode;
        while (!stopping && !reader.ended) {
            auto block = queue.next();
            if (!block) {
                if (stopping || reader.ended) break;
                throw std::runtime_error("ASH1 DMA ended unexpectedly");
            }
            if (!analog_timed::accept_batched(reader, block, 16384, audio_cb,
                    [&](const audio_timing::Event& e) { evidence.timing(e); }))
                throw std::runtime_error("ASH1 block validation");
            queue.release();
            const auto& st_ev = demod.stats();
            const auto now_ev = Clock::now();
            if (st_ev.ac3_frames_ok > last_ev_ok_frames) {
                last_ev_ok_frames = st_ev.ac3_frames_ok;
                last_ev_ok_time = now_ev;
            }
            const bool fresh_ac3 = st_ev.locked && st_ev.ac3_frames_ok >= 3 &&
                                   (now_ev - last_ev_ok_time) <= std::chrono::milliseconds(1500);
            // Fast Auto-probe reject (~500 ms = 30 active NTSC fields): require zero synced frames AND
            // absence of a 4-quadrant balanced 2.88 MHz QPSK carrier (distinguishing real 2.88 MHz QPSK
            // from the 2.8125 MHz Right Analog FM carrier, which sits pinned in one DQPSK quadrant).
            const bool qpsk_carrier_likely = st_ev.qpsk_quadrant_balanced && st_ev.dqpsk_snr_db >= 5.5f;
            const bool ac3_absent = !fresh_ac3 && evidence.field_count() >= 30 &&
                                    st_ev.frames_synced == 0 && st_ev.ac3_frames_ok == 0 &&
                                    !qpsk_carrier_likely;
            uint32_t ac3_flags = fresh_ac3 ? AdcTrackEvidence::kFlagAc3Locked : 0u;
            if (ac3_absent) ac3_flags |= AdcTrackEvidence::kFlagAc3Absent;
            const bool force_ev = (ac3_absent && !ac3_absent_reported) ||
                                  (fresh_ac3 && !ac3_locked_reported);
            if (ac3_absent && !ac3_absent_reported) ac3_absent_reported = true;
            if (fresh_ac3 && !ac3_locked_reported) ac3_locked_reported = true;
            evidence.update(st_ev.ac3_frames_ok, ac3_flags, force_ev);
            if (live_ctrl.poll()) {
                if (bitstream_mode) bs_ring.set_lip_sync_ms(live_ctrl.lip_sync_ms);
                else pcm_out->set_lip_sync_ms(live_ctrl.lip_sync_ms);
            }
            if (telemetry.enabled()) {
                audio_live::TelemetryPublisher::Snapshot ts{};
                ts.source = "ac3";
                ts.mode = bitstream_mode ? "bitstream" : "pcm";
                ts.rate = bitstream_mode ? 48000 : 44100;
                ts.lip_sync_ms = live_ctrl.lip_sync_ms;
                char cbuf[64];
                std::snprintf(cbuf, sizeof(cbuf), "AC-3 RF %s (SNR %.1f dB)",
                              bitstream_mode ? "5.1 Bitstream" : "2.0 Stereo", st_ev.dqpsk_snr_db);
                ts.codec = cbuf;
                ts.locked = st_ev.locked;
                ts.frames_ok = st_ev.ac3_frames_ok;
                ts.errors = st_ev.ac3_frames_bad_crc;
                ts.extra_errors = st_ev.c1.corrected_1err + st_ev.c2.corrected_eras;
                ts.extra_label = "RS corr";
                telemetry.maybe_publish(ts);
            }
            if (!ready_written && reader.sequence >= 1) {
                std::ofstream ready(argv[4]);
                if (!(ready << "READY\n")) throw std::runtime_error("write ac3 ready file");
                ready_written = true;
            }
            if (Clock::now() >= progress) {
                guard.check();
                const auto& st = demod.stats();
                if (bitstream_mode) {
                    std::cerr << "live ac3-5.1 frames=" << bs_out->submitted()
                              << " data_bursts=" << bs_ring.data_bursts
                              << " pause_bursts=" << bs_ring.pause_bursts
                              << " ac3_ok=" << st.ac3_frames_ok
                              << " ac3_bad=" << st.ac3_frames_bad_crc
                              << " locked=" << st.locked
                              << " snr_db=" << st.dqpsk_snr_db
                              << " c1_1e=" << st.c1.corrected_1err
                              << " c2_er=" << st.c2.corrected_eras
                              << " ring=" << bs_ring.queued_frames()
                              << " dma_backlog=" << queue.queued()
                              << " return_faults=" << io.read(14) << '\n';
                } else {
                    std::cerr << "live ac3 frames=" << pcm_out->submitted()
                              << " valid=" << pcm_out->valid
                              << " ac3_ok=" << st.ac3_frames_ok
                              << " ac3_bad=" << st.ac3_frames_bad_crc
                              << " locked=" << st.locked
                              << " snr_db=" << st.dqpsk_snr_db
                              << " c1_1e=" << st.c1.corrected_1err
                              << " c2_er=" << st.c2.corrected_eras
                              << " ring=" << stereo_ring.size()
                              << " peak_lr=" << pcm_out->left_peak << "," << pcm_out->right_peak
                              << " dma_backlog=" << queue.queued()
                              << " return_faults=" << io.read(14) << '\n';
                    pcm_out->left_peak = pcm_out->right_peak = 0;
                }
                progress = Clock::now() + std::chrono::seconds(5);
            }
        }
        if (reader.ended) {
            if (bitstream_mode) bs_out->finish();
            else pcm_out->finish();
        }
        guard.off();
        if (ioctl(dma.fd, ANALOG_DMA_STOP)) throw std::runtime_error("analog DMA stop");
        const auto& st = demod.stats();
        std::cout << "{\"status\":\"AC3_PASS\",\"output\":\""
                  << (bitstream_mode ? "bitstream" : "stereo")
                  << "\",\"ac3_ok\":" << st.ac3_frames_ok
                  << ",\"ac3_bad_crc\":" << st.ac3_frames_bad_crc
                  << ",\"locked\":" << (st.locked ? "true" : "false")
                  << ",\"snr_db\":" << st.dqpsk_snr_db
                  << ",\"pcm_decoded\":" << pcm_frames_decoded
                  << ",\"pcm_frames\":" << (bitstream_mode ? bs_out->submitted() : pcm_out->submitted())
                  << ",\"pcm_valid\":" << (bitstream_mode ? bs_out->submitted() : pcm_out->valid)
                  << ",\"bitstream_bursts\":" << bs_ring.data_bursts
                  << ",\"pause_bursts\":" << bs_ring.pause_bursts
                  << ",\"c1_1err\":" << st.c1.corrected_1err
                  << ",\"c1_unc\":" << st.c1.uncorrectable
                  << ",\"c2_eras\":" << st.c2.corrected_eras
                  << ",\"c2_unc\":" << st.c2.uncorrectable
                  << ",\"ring_ovf\":" << (bitstream_mode ? bs_ring.overflows : stereo_ring.overflows)
                  << ",\"ring_udf\":" << (bitstream_mode ? bs_ring.underflows : stereo_ring.underflows) << "}\n";
        return 0;
    } catch (const std::exception& error) {
        std::cerr << "live ac3: " << error.what() << '\n';
        return 1;
    }
}
