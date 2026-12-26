// Continuous NTSC LaserDisc DTS (DTS-LD / 44.1 kHz EFM digital track) decoder:
//   - 2.0 stereo HDMI LPCM @ 44.1 kHz via libdca (ENDGAME_DTS_OUTPUT=stereo, default), OR
//   - 5.1 IEC 61937-5 Type 11/12/13 bitstream passthrough @ 44.1 kHz (ENDGAME_DTS_OUTPUT=bitstream).
#include "../hps/dts_iec61937.hpp"
#include "../hps/dts_pcm_decoder.hpp"
#include "../hps/audio_live_telemetry.hpp"
#include "../hps/analog_timed_block.hpp"
#include "../hps/linux/analog_dma_uapi.h"
#include "rf_source_guard.hpp"
#include "cubic_stereo.hpp"
#include "adc_track_evidence.hpp"
#include "audio_return_device.hpp"
#include "efm_incremental.h"
#include "efm_playback_budget.hpp"
#include <QLoggingCategory>
#include <algorithm>
#include <array>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <csignal>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <exception>
#include <fcntl.h>
#include <fstream>
#include <iostream>
#include <memory>
#include <mutex>
#include <sched.h>
#include <stdexcept>
#include <string>
#include <sys/ioctl.h>
#include <thread>
#include <unistd.h>
#include <vector>

using Clock = std::chrono::steady_clock;

static volatile std::sig_atomic_t stopping = 0;
static void request_stop(int) { stopping = 1; }

static void pin_cpu(int cpu) {
    if (cpu < 0) return;
    cpu_set_t set;
    CPU_ZERO(&set);
    CPU_SET(cpu, &set);
    if (sched_setaffinity(0, sizeof(set), &set))
        throw std::runtime_error("sched_setaffinity failed");
}

static analog_dma_status dma_status(int fd) {
    analog_dma_status s{};
    if (ioctl(fd, ANALOG_DMA_STATUS, &s)) throw std::runtime_error("ANALOG_DMA_STATUS");
    return s;
}

// Blocking, backpressure-aware HDMI PCM1 return worker (pinned to CPU 3).
// Preserves fail-closed Writer::begin (word 27 check for IEC 61937 DTS) and
// exposes queue occupancy for burst-aligned drift trimming in bitstream mode.
template <class Sink>
class DtsReturnStream {
    struct Packet {
        uint64_t first = 0;
        unsigned n = 0;
        std::array<audio_return::Sample, 256> samples{};
    };
    Sink& sink_;
    uint64_t epoch_;
    uint64_t next_ = 0;
    unsigned prefill_;
    audio_stream::ReturnFormat format_;
    std::array<Packet, 64> queue_{};
    unsigned rd_ = 0, size_ = 0;
    std::mutex mutex_;
    std::condition_variable changed_;
    std::thread worker_;
    bool ended_ = false;
    std::atomic<bool> cancelled_{false};
    std::exception_ptr error_;

    void run() {
        try {
            pin_cpu(3);
            {
                std::unique_lock<std::mutex> lock(mutex_);
                changed_.wait(lock, [&] { return size_ >= prefill_ || ended_ || cancelled_; });
                if (cancelled_) return;
                if (!size_ && ended_) return;
            }
            sink_.begin(epoch_, 0, format_, true);
            bool audible = false;
            for (;;) {
                Packet p;
                {
                    std::unique_lock<std::mutex> lock(mutex_);
                    changed_.wait(lock, [&] { return size_ > 0 || ended_ || cancelled_; });
                    if (cancelled_) break;
                    if (!size_ && ended_) break;
                    p = queue_[rd_];
                    rd_ = (rd_ + 1) % queue_.size();
                    --size_;
                }
                changed_.notify_one();
                sink_.pcm(epoch_, p.first, p.samples.data(), p.n);
                if (!audible) {
                    sink_.mute(false);
                    audible = true;
                }
            }
            if (!cancelled_) {
                for (int i = 0; i < 15; ++i) {
                    std::this_thread::sleep_for(std::chrono::milliseconds(10));
                    sink_.check();
                }
            }
            sink_.mute();
            sink_.stop();
        } catch (...) {
            try {
                sink_.mute();
                sink_.stop();
            } catch (...) {}
            std::lock_guard<std::mutex> lock(mutex_);
            error_ = std::current_exception();
            changed_.notify_all();
        }
    }

public:
    unsigned peak = 0;

    DtsReturnStream(Sink& sink, uint64_t epoch, audio_stream::ReturnFormat fmt, unsigned prefill = 12)
        : sink_(sink), epoch_(epoch), prefill_(prefill), format_(fmt) {
        if (!epoch || !prefill || prefill > queue_.size())
            throw std::invalid_argument("invalid DtsReturnStream epoch/prefill");
        worker_ = std::thread([this] { run(); });
    }

    ~DtsReturnStream() {
        if (worker_.joinable()) {
            {
                std::lock_guard<std::mutex> lock(mutex_);
                cancelled_ = true;
            }
            changed_.notify_all();
            worker_.join();
        }
    }

    unsigned queued_packets() {
        std::lock_guard<std::mutex> lock(mutex_);
        return size_;
    }

    uint64_t submitted() {
        std::lock_guard<std::mutex> lock(mutex_);
        return next_;
    }

    void check_error() {
        std::lock_guard<std::mutex> lock(mutex_);
        if (error_) std::rethrow_exception(error_);
    }

    void push_packet(const audio_return::Sample* samples, unsigned n) {
        if (!n || n > 256) throw std::invalid_argument("packet size");
        std::unique_lock<std::mutex> lock(mutex_);
        changed_.wait(lock, [&] { return size_ < queue_.size() || cancelled_ || error_ != nullptr; });
        if (error_) std::rethrow_exception(error_);
        if (ended_ || cancelled_) return;
        auto& p = queue_[(rd_ + size_) % queue_.size()];
        p.first = next_;
        p.n = n;
        std::copy(samples, samples + n, p.samples.begin());
        ++size_;
        next_ += n;
        peak = std::max(peak, size_);
        changed_.notify_one();
    }

    void finish() {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            ended_ = true;
        }
        changed_.notify_all();
        if (worker_.joinable()) worker_.join();
        if (error_) std::rethrow_exception(error_);
    }
};

// Clock-matched 44.1 kHz -> 44,097.90 Hz (903125/903168) stereo output for TV-safe DTS 2.0 downmix.
class DtsStereoOutput {
    using Stream = DtsReturnStream<audio_return::Writer<AudioReturnDevice>>;
    // Exact FPGA audio_pll = 11.2890625 MHz => 22,578,125 / 512 Hz = 44,100 * 903125 / 903168 Hz
    static constexpr double kStep = 903168.0 / 903125.0;

    Stream stream_;
    CubicStereo cubic_;
    audio_live::StereoDelayLine delay_;
    audio_live::TelemetryPublisher* telemetry_ = nullptr;
    std::array<audio_return::Sample, 256> packet_{};
    unsigned count_ = 0;

    static audio_stream::ReturnFormat format() {
        audio_stream::ReturnFormat f;
        f.source = audio_stream::Source::dts;
        f.payload = audio_stream::Payload::pcm_s16_stereo;
        f.rate = 44100;
        f.channels = 2;
        f.bits = 16;
        return f;
    }

    static int16_t quantize(float v) {
        long q = std::lround(double(v) * 32768.0);
        return int16_t(std::clamp(q, -32768L, 32767L));
    }

    void emit_sample(int16_t l, int16_t r, uint8_t good) {
        auto out_s = delay_.process({l, r, good});
        if (telemetry_) telemetry_->observe_pcm(out_s.left, out_s.right);
        packet_[count_++] = out_s;
        if (count_ == packet_.size()) {
            stream_.push_packet(packet_.data(), count_);
            count_ = 0;
        }
    }

public:
    uint64_t decoded_samples = 0;
    uint64_t muted_samples = 0;

    DtsStereoOutput(audio_return::Writer<AudioReturnDevice>& sink, uint64_t epoch,
                    int lip_sync_ms = 0, audio_live::TelemetryPublisher* tel = nullptr)
        : stream_(sink, epoch, format(), 5), delay_(44100, lip_sync_ms, 40), telemetry_(tel) {}

    void set_lip_sync_ms(int ms) { delay_.set_delay_ms(ms); }

    void push_pcm(const int16_t* interleaved_lr, size_t n_frames, bool valid) {
        // Process in <=128-frame slices so CubicStereo's 512-frame ring never overflows.
        size_t off = 0;
        while (off < n_frames) {
            const unsigned chunk = unsigned(std::min<size_t>(128, n_frames - off));
            std::array<float, 256> in{};
            std::array<float, 320> out{};
            for (unsigned i = 0; i < chunk; ++i) {
                in[i * 2 + 0] = valid ? (float(interleaved_lr[(off + i) * 2 + 0]) / 32768.0f) : 0.0f;
                in[i * 2 + 1] = valid ? (float(interleaved_lr[(off + i) * 2 + 1]) / 32768.0f) : 0.0f;
            }
            const unsigned produced = cubic_.process(in.data(), chunk, out.data(), out.size() / 2, kStep, false);
            for (unsigned i = 0; i < produced; ++i) {
                if (valid) {
                    emit_sample(quantize(out[i * 2 + 0]), quantize(out[i * 2 + 1]), 3);
                    ++decoded_samples;
                } else {
                    emit_sample(0, 0, 0);
                    ++muted_samples;
                }
            }
            off += chunk;
        }
    }

    void push_silence(size_t n_frames) {
        std::array<int16_t, 256> zeros{};
        size_t rem = n_frames;
        while (rem > 0) {
            const size_t c = std::min<size_t>(128, rem);
            push_pcm(zeros.data(), c, false);
            rem -= c;
        }
    }

    void check_error() { stream_.check_error(); }
    uint64_t submitted() { return stream_.submitted(); }
    void finish() {
        if (count_ > 0) {
            stream_.push_packet(packet_.data(), count_);
            count_ = 0;
        }
        stream_.finish();
    }
};

// Burst-aligned IEC 61937-5 5.1 DTS passthrough @ 44.1 kHz (audio_mode = 2).
class DtsBitstreamOutput {
    using Stream = DtsReturnStream<audio_return::Writer<AudioReturnDevice>>;
    Stream stream_;
    std::ofstream* iec_dump_ = nullptr;
    unsigned target_packets_ = 8;
    unsigned pad_pause_bursts_ = 0;
    unsigned drop_data_frames_ = 0;

    static unsigned packets_for_ms(int lip_sync_ms) {
        return unsigned(std::clamp<long>(8L + std::lround(double(lip_sync_ms) * 44.1 / 256.0), 4L, 34L));
    }

    static audio_stream::ReturnFormat format() {
        audio_stream::ReturnFormat f;
        f.source = audio_stream::Source::dts;
        f.payload = audio_stream::Payload::iec61937_dts;
        f.rate = 44100;
        f.channels = 2;
        f.bits = 16;
        return f;
    }

    void emit_burst_raw(const dts_ld::Iec61937DtsBurst& b) {
        if (iec_dump_ && *iec_dump_) {
            for (const auto& s : b.frames) {
                const uint16_t l = uint16_t(s.left);
                const uint16_t r = uint16_t(s.right);
                const char bytes[4] = {
                    char(l & 0xFFu), char(l >> 8),
                    char(r & 0xFFu), char(r >> 8)
                };
                iec_dump_->write(bytes, 4);
            }
        }
        if (b.is_pause) ++pause_bursts;
        else ++data_bursts;

        size_t off = 0;
        while (off < b.frames.size()) {
            const unsigned n = unsigned(std::min<size_t>(256, b.frames.size() - off));
            stream_.push_packet(b.frames.data() + off, n);
            off += n;
        }
    }

public:
    uint64_t data_bursts = 0;
    uint64_t pause_bursts = 0;
    uint64_t trimmed_bursts = 0;

    DtsBitstreamOutput(audio_return::Writer<AudioReturnDevice>& sink, uint64_t epoch,
                       std::ofstream* iec_dump = nullptr, int lip_sync_ms = 0)
        : stream_(sink, epoch, format(), packets_for_ms(lip_sync_ms)),
          iec_dump_(iec_dump),
          target_packets_(packets_for_ms(lip_sync_ms)) {}

    void set_lip_sync_ms(int ms) {
        const unsigned new_target = packets_for_ms(ms);
        const int delta_pkts = int(new_target) - int(target_packets_);
        target_packets_ = new_target;
        if (delta_pkts > 0) {
            drop_data_frames_ = 0;
            pad_pause_bursts_ = std::min<unsigned>(16u, pad_pause_bursts_ + unsigned((delta_pkts + 1) / 2));
        } else if (delta_pkts < 0) {
            pad_pause_bursts_ = 0;
            drop_data_frames_ = std::min<unsigned>(16384u, drop_data_frames_ + unsigned(-delta_pkts) * 256u);
        }
    }

    void push_burst(const dts_ld::Iec61937DtsBurst& b, bool allow_trim = true) {
        while (pad_pause_bursts_ > 0 && stream_.queued_packets() < 56) {
            --pad_pause_bursts_;
            dts_ld::Iec61937DtsBurst pause{};
            dts_ld::pack_iec61937_dts_pause(pause, 512);
            emit_burst_raw(pause);
        }
        if (drop_data_frames_ > 0 && stream_.queued_packets() > 4) {
            const unsigned b_frames = unsigned(b.frames.size());
            drop_data_frames_ = (drop_data_frames_ > b_frames) ? (drop_data_frames_ - b_frames) : 0u;
            ++trimmed_bursts;
            return;
        }
        // On a long live disc (-47.6 ppm clock difference -> 1 burst every ~4.1 min),
        // shed one whole burst cleanly at a burst boundary if queue rises above high water.
        const unsigned high_water = std::min<unsigned>(58u, std::max<unsigned>(48u, target_packets_ + 16u));
        if (allow_trim && stream_.queued_packets() >= high_water) {
            ++trimmed_bursts;
            return;
        }
        emit_burst_raw(b);
    }

    void check_error() { stream_.check_error(); }
    uint64_t submitted() { return stream_.submitted(); }
    void finish() { stream_.finish(); }
};

struct DtsPipeline {
    bool bitstream_mode = false;
    bool allow_trim = true;
    dts_ld::DtsPcmDecoder decoder;
    dts_ld::StereoPcmFrame decoded_pcm{};
    dts_ld::Iec61937DtsBurst burst{};
    std::unique_ptr<DtsStereoOutput> stereo_out;
    std::unique_ptr<DtsBitstreamOutput> bs_out;
    std::ofstream* core_dump = nullptr;
    dts_ld::DtsStreamExtractor extractor;

    uint64_t efm_blocks = 0;
    uint64_t qualified_blocks = 0;
    uint64_t boundaries = 0;
    uint64_t dts_frames_decoded = 0;
    size_t unlocked_samples_acc = 0;

    DtsPipeline(audio_return::Writer<AudioReturnDevice>& sink, uint64_t epoch,
                bool bitstream, bool trim_enabled,
                std::ofstream* core_dump_file, std::ofstream* iec_dump_file,
                int lip_sync_ms = 0, audio_live::TelemetryPublisher* tel = nullptr)
        : bitstream_mode(bitstream),
          allow_trim(trim_enabled),
          decoder(/*dolby_downmix=*/false, /*enable_drc=*/false),
          core_dump(core_dump_file),
          extractor([this](const dts_ld::DtsCoreFrame& fr) { on_dts_frame(fr); }) {
        if (bitstream_mode) {
            bs_out = std::make_unique<DtsBitstreamOutput>(sink, epoch, iec_dump_file, lip_sync_ms);
        } else {
            stereo_out = std::make_unique<DtsStereoOutput>(sink, epoch, lip_sync_ms, tel);
        }
    }

    void on_dts_frame(const dts_ld::DtsCoreFrame& fr) {
        unlocked_samples_acc = 0;
        if (core_dump && *core_dump && fr.valid) {
            core_dump->write(reinterpret_cast<const char*>(fr.core_bytes.data()),
                             std::streamsize(fr.core_bytes.size()));
        }
        if (bitstream_mode) {
            dts_ld::pack_iec61937_dts(fr, burst);
            bs_out->push_burst(burst, allow_trim);
        } else {
            if (decoder.decode(fr, decoded_pcm)) {
                ++dts_frames_decoded;
                stereo_out->push_pcm(decoded_pcm.interleaved.data(), decoded_pcm.pcm_samples, true);
            } else {
                stereo_out->push_silence(fr.pcm_samples ? fr.pcm_samples : 512u);
            }
        }
    }

    void push_efm_stereo(const int16_t* samples_lr, const uint8_t* quality_lr, size_t stereo_frames) {
        const uint64_t before_ok = extractor.stats().frames_ok;
        const bool was_locked = extractor.stats().locked;
        extractor.push_efm_samples(samples_lr, quality_lr, stereo_frames);
        if (!extractor.stats().locked && !was_locked && extractor.stats().frames_ok == before_ok) {
            unlocked_samples_acc += stereo_frames;
            while (unlocked_samples_acc >= 512) {
                unlocked_samples_acc -= 512;
                if (bitstream_mode) {
                    dts_ld::pack_iec61937_dts_pause(burst, 512);
                    bs_out->push_burst(burst, allow_trim);
                } else {
                    stereo_out->push_silence(512);
                }
            }
        }
    }

    void on_efm_block(const EfmPcmBlock& b) {
        ++efm_blocks;
        if (b.section_rf_good) ++qualified_blocks;
        push_efm_stereo(b.samples, b.quality, 588);
    }

    void on_efm_boundary(const EfmBoundary&) {
        ++boundaries;
        extractor.reset();
        unlocked_samples_acc = 0;
    }

    void check_error() {
        if (bitstream_mode) bs_out->check_error();
        else stereo_out->check_error();
    }

    uint64_t submitted() {
        return bitstream_mode ? bs_out->submitted() : stereo_out->submitted();
    }

    void finish() {
        if (bitstream_mode) bs_out->finish();
        else stereo_out->finish();
    }

    void log_progress() {
        const auto& st = extractor.stats();
        std::cerr << "DTS progress: locked=" << (st.locked ? 1 : 0)
                  << " fmt=" << int(st.detected_format)
                  << " frames_ok=" << st.frames_ok
                  << " bad_q=" << st.bad_quality_frames
                  << " sync_loss=" << st.sync_losses
                  << " efm_blk=" << efm_blocks
                  << " mode=" << (bitstream_mode ? "bitstream" : "stereo");
        if (bitstream_mode) {
            std::cerr << " data_bursts=" << bs_out->data_bursts
                      << " pause_bursts=" << bs_out->pause_bursts
                      << " trimmed=" << bs_out->trimmed_bursts;
        } else {
            std::cerr << " decoded=" << dts_frames_decoded
                      << " pcm_ok=" << stereo_out->decoded_samples
                      << " pcm_mute=" << stereo_out->muted_samples;
        }
        std::cerr << " hdmi_frames=" << submitted() << '\n';
    }
};

int main(int argc, char** argv) {
    int fd = -1;
    try {
        if (argc != 7) {
            throw std::invalid_argument("usage: dts-adc session epoch rf_origin ready_file records_file timing_file");
        }
        analog_dma_start start{std::stoull(argv[1]), std::stoull(argv[2]), std::stoull(argv[3])};
        if (!start.session || !start.epoch)
            throw std::runtime_error("nonzero session/epoch required");

        std::signal(SIGTERM, request_stop);
        std::signal(SIGINT, request_stop);
        QLoggingCategory::setFilterRules("*.debug=false\n*.info=false");

        const char* rf_mode_env = std::getenv("ENDGAME_RF_MODE");
        const bool live_adc = rf_mode_env && std::strcmp(rf_mode_env, "adc") == 0;
        if (rf_mode_env && !live_adc && std::strcmp(rf_mode_env, "stream") != 0)
            throw std::runtime_error("unknown ENDGAME_RF_MODE");

        const char* out_mode_env = std::getenv("ENDGAME_DTS_OUTPUT");
        const bool bitstream_mode = out_mode_env && std::strcmp(out_mode_env, "bitstream") == 0;
        if (out_mode_env && !bitstream_mode && std::strcmp(out_mode_env, "stereo") != 0)
            throw std::runtime_error("unknown ENDGAME_DTS_OUTPUT (expected stereo or bitstream)");

        std::ofstream core_dump;
        if (const char* p = std::getenv("ENDGAME_DTS_DUMP"); p && *p) {
            core_dump.open(p, std::ios::binary);
            if (!core_dump) throw std::runtime_error("cannot open ENDGAME_DTS_DUMP");
        }
        std::ofstream iec_dump;
        if (const char* p = std::getenv("ENDGAME_DTS_IEC_DUMP"); p && *p) {
            iec_dump.open(p, std::ios::binary);
            if (!iec_dump) throw std::runtime_error("cannot open ENDGAME_DTS_IEC_DUMP");
        }

        pin_cpu(2);

        // Optional direct raw 16-bit LE stereo PCM input for hardware verification on DE25
        if (const char* pcm_input_path = std::getenv("ENDGAME_DTS_PCM_INPUT"); pcm_input_path && *pcm_input_path) {
            std::ifstream in(pcm_input_path, std::ios::binary);
            if (!in) throw std::runtime_error("cannot open ENDGAME_DTS_PCM_INPUT");
            AudioReturnDevice io;
            audio_return::Writer<AudioReturnDevice> writer(io);
            DtsPipeline pipe(writer, start.epoch, bitstream_mode, /*trim_enabled=*/false,
                             core_dump.is_open() ? &core_dump : nullptr,
                             iec_dump.is_open() ? &iec_dump : nullptr);
            auto t0 = Clock::now();
            std::array<int16_t, 1176> buf{};
            while (!stopping && in) {
                in.read(reinterpret_cast<char*>(buf.data()), std::streamsize(buf.size() * sizeof(int16_t)));
                const size_t got_stereo = size_t(in.gcount()) / 4u;
                if (got_stereo == 0) break;
                pipe.push_efm_stereo(buf.data(), nullptr, got_stereo);
                pipe.check_error();
            }
            pipe.finish();
            const double elapsed_s = std::chrono::duration<double>(Clock::now() - t0).count();
            const auto& st = pipe.extractor.stats();
            std::cout << "{\"status\":\"PCM_INPUT_PASS\",\"mode\":\"" << (bitstream_mode ? "bitstream" : "stereo")
                      << "\",\"frames_ok\":" << st.frames_ok
                      << ",\"decoded_frames\":" << pipe.dts_frames_decoded
                      << ",\"sync_losses\":" << st.sync_losses
                      << ",\"hdmi_frames\":" << pipe.submitted()
                      << ",\"elapsed_s\":" << elapsed_s << "}\n";
            return 0;
        }

        fd = open("/dev/endgame-analog-dma", O_RDWR | O_CLOEXEC | O_NOFOLLOW);
        if (fd < 0) throw std::runtime_error("open /dev/endgame-analog-dma");
        uint32_t format = 0;
        if (ioctl(fd, ANALOG_DMA_FORMAT, &format) ||
            (format != efm_timed::magic && format != analog_timed::magic))
            throw std::runtime_error("ESH1 endpoint required");
        auto before = dma_status(fd);
        if (!(before.status & 4) || (before.status & 256) || start.session <= before.session)
            throw std::runtime_error("requires quiescent DMA endpoint and new session");

        AudioReturnDevice io;
        RfSourceGuard source_guard(io);
        if (live_adc && !source_guard.supported())
            throw std::runtime_error("ADC source image required");
        source_guard.off();

        audio_live::LiveControl live_ctrl(-40, 150);
        audio_live::TelemetryPublisher telemetry;
        audio_return::Writer<AudioReturnDevice> writer(io);
        DtsPipeline pipe(writer, start.epoch, bitstream_mode, /*trim_enabled=*/true,
                         core_dump.is_open() ? &core_dump : nullptr,
                         iec_dump.is_open() ? &iec_dump : nullptr,
                         live_ctrl.lip_sync_ms, &telemetry);
        std::cerr << "DTS-LD decoder ("
                  << (bitstream_mode ? "5.1 IEC 61937-5 bitstream @ 44.1 kHz" : "2.0 stereo PCM @ 44.1 kHz")
                  << "), rf_mode: " << (live_adc ? "adc" : "stream") << '\n';

        EfmIncremental efm_dec(
            [](void* p, const EfmPcmBlock& b) { static_cast<DtsPipeline*>(p)->on_efm_block(b); },
            [](void* p, const EfmBoundary& b) { static_cast<DtsPipeline*>(p)->on_efm_boundary(b); },
            &pipe, 2048);

        AdcTrackEvidence evidence(start.session);
        efm_timed::Reader reader;
        if (!reader.begin(start.session, start.epoch, start.rf_origin))
            throw std::runtime_error("ESH1 reader begin");
        if (ioctl(fd, AUDIO_DMA_START_EFM, &start))
            throw std::runtime_error("AUDIO_DMA_START_EFM failed");

        const auto budget = EfmPlaybackBudget::parse(std::getenv("ENDGAME_RF_SAMPLES"));
        auto progress_deadline = Clock::now() + std::chrono::seconds(5);
        auto ready_deadline = Clock::now() + std::chrono::seconds(live_adc ? 10 : budget.seconds);
        auto stream_deadline = Clock::now() + std::chrono::seconds(budget.seconds);
        while (ioctl(fd, ANALOG_DMA_READY)) {
            if (errno != EAGAIN || Clock::now() > ready_deadline)
                throw std::runtime_error("ESH1 ready timeout");
            usleep(100);
        }
        if (ioctl(fd, ANALOG_DMA_FORMAT, &format) || format != efm_timed::magic)
            throw std::runtime_error("active ESH1 endpoint required");

        source_guard.select(live_adc ? 1 : 2);
        {
            std::ofstream ready(argv[4]);
            if (!(ready << "READY\n")) throw std::runtime_error("write ready file");
        }

        uint64_t records = 0, timing = 0, blocks = 0, peak = 0;
        std::array<unsigned char, 16384> data{};
        while (!reader.ended && !stopping) {
            evidence.update(pipe.qualified_blocks);
            if (live_ctrl.poll()) {
                if (bitstream_mode && pipe.bs_out) {
                    pipe.bs_out->set_lip_sync_ms(live_ctrl.lip_sync_ms);
                } else if (!bitstream_mode && pipe.stereo_out) {
                    pipe.stereo_out->set_lip_sync_ms(live_ctrl.lip_sync_ms);
                }
            }
            if (telemetry.enabled()) {
                const auto& st = pipe.extractor.stats();
                audio_live::TelemetryPublisher::Snapshot ts{};
                ts.source = "dts";
                ts.mode = bitstream_mode ? "bitstream" : "pcm";
                ts.rate = 44100;
                ts.lip_sync_ms = live_ctrl.lip_sync_ms;
                ts.codec = bitstream_mode ? "DTS-LD 5.1 Bitstream" : "DTS-LD 2.0 Stereo";
                ts.locked = st.locked;
                ts.frames_ok = st.frames_ok;
                ts.errors = st.bad_quality_frames;
                ts.extra_errors = st.sync_losses;
                ts.extra_label = "sync loss";
                telemetry.maybe_publish(ts);
            }
            auto s = dma_status(fd);
            if ((s.status & 264) || s.session != start.session || s.produced < s.consumed ||
                s.produced - s.consumed > 64)
                throw std::runtime_error("ESH1 DMA fault");
            if (Clock::now() >= progress_deadline) {
                pipe.log_progress();
                source_guard.check();
                progress_deadline = Clock::now() + std::chrono::seconds(5);
            }
            peak = std::max<uint64_t>(peak, s.produced - s.consumed);
            if (!live_adc && Clock::now() > stream_deadline) {
                throw std::runtime_error("capture timeout");
            }
            auto n = read(fd, data.data(), data.size());
            if (n < 0 && (errno == EAGAIN || errno == EINTR)) {
                usleep(20);
                continue;
            }
            if (n != 16384 || (!live_adc && ++blocks > budget.blocks))
                throw std::runtime_error("short/oversize ESH1 read n=" + std::to_string(n));
            if (live_adc) ++blocks;
            if (!reader.accept(
                    data.data(), data.size(),
                    [&](const unsigned char* p, size_t cnt) {
                        records += cnt;
                        if (!efm_dec.feed(p, 16 * cnt))
                            throw std::runtime_error("EfmIncremental feed");
                    },
                    [&](const audio_timing::Event& e) {
                        evidence.timing(e);
                        ++timing;
                    }))
                throw std::runtime_error("ESH1 validation");
            pipe.check_error();
        }

        if (live_adc && stopping) {
            source_guard.off();
            if (ioctl(fd, ANALOG_DMA_STOP)) throw std::runtime_error("ADC stop");
            auto stop_deadline = Clock::now() + std::chrono::seconds(2);
            while (!(dma_status(fd).status & 4)) {
                if (Clock::now() > stop_deadline) throw std::runtime_error("ADC stop timeout");
                usleep(100);
            }
            close(fd);
            fd = -1;
            pipe.finish();
            std::cout << "{\"status\":\"LIVE_STOPPED\"}\n";
            return 0;
        }

        if (!efm_dec.finish(false)) throw std::runtime_error("EfmIncremental finish");
        pipe.finish();
        if (ioctl(fd, ANALOG_DMA_STOP)) throw std::runtime_error("ESH1 stop");
        auto stop_deadline = Clock::now() + std::chrono::seconds(2);
        while (!(dma_status(fd).status & 4)) {
            if (Clock::now() > stop_deadline) throw std::runtime_error("ESH1 stop timeout");
            usleep(100);
        }
        close(fd);
        fd = -1;
        const auto& st = pipe.extractor.stats();
        std::cout << "{\"status\":\"CAPTURE_PASS\",\"mode\":\"" << (bitstream_mode ? "bitstream" : "stereo")
                  << "\",\"records\":" << records
                  << ",\"timing\":" << timing
                  << ",\"blocks\":" << blocks
                  << ",\"ring_peak\":" << peak
                  << ",\"dts_frames_ok\":" << st.frames_ok
                  << ",\"dts_decoded\":" << pipe.dts_frames_decoded
                  << ",\"sync_losses\":" << st.sync_losses
                  << ",\"hdmi_frames\":" << pipe.submitted() << "}\n";
        return 0;
    } catch (const std::exception& e) {
        if (fd >= 0) {
            ioctl(fd, ANALOG_DMA_STOP);
            close(fd);
        }
        std::cerr << "dts-adc error: " << e.what() << '\n';
        return 1;
    }
}
