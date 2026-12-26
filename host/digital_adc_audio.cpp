// Live ADC & bounded ESH1 EFM digital PCM decoder (digital-adc) with:
//   - DisplaySyncServo continuous A/V phase tracking
//   - StereoDelayLine click-free live lip-sync (-40..+150 ms)
//   - DtsGuard 14-bit DTS-LD detection & hiss muting across boundaries
//   - Fast analog-only EFM carrier absence detection via ESH1 record density
//   - Unbounded live ADC playback (no 2-hour cutoff) & EINTR-safe DMA reads
#include "../hps/analog_timed_block.hpp"
#include "servo_pcm.hpp"
#include "efm_incremental.h"
#include "efm_live_recovering_audio.hpp"
#include "audio_return_device.hpp"
#include "rf_source_guard.hpp"
#include "adc_track_evidence.hpp"
#include "efm_playback_budget.hpp"
#include "../hps/dts_iec61937.hpp"
#include "../hps/audio_live_telemetry.hpp"
#include "../hps/linux/analog_dma_uapi.h"
#include <QLoggingCategory>
#include <array>
#include <cerrno>
#include <chrono>
#include <csignal>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <fstream>
#include <iostream>
#include <sched.h>
#include <stdexcept>
#include <sys/ioctl.h>
#include <unistd.h>

static volatile std::sig_atomic_t adc_stop = 0;
static void adc_signal(int) { adc_stop = 1; }
using Clock = std::chrono::steady_clock;

static analog_dma_status dma_status(int fd) {
    analog_dma_status s{};
    if (ioctl(fd, ANALOG_DMA_STATUS, &s)) throw std::runtime_error("status");
    return s;
}

int main(int argc, char** argv) {
    int fd = -1;
    try {
        if (argc != 7 && argc != 8) {
            throw std::runtime_error(
                "usage: digital-adc session epoch rf_origin ready_file records_file timing_file [mirror_file]");
        }
        analog_dma_start start{std::stoull(argv[1]), std::stoull(argv[2]), std::stoull(argv[3])};
        if (!start.session || !start.epoch)
            throw std::runtime_error("nonzero session/epoch required");
        std::ofstream records("/dev/null", std::ios::binary), events("/dev/null", std::ios::binary);
        if (!records || !events) throw std::runtime_error("output files");
        std::ofstream mirror;
        if (argc == 8) {
            mirror.open(argv[7], std::ios::binary);
            if (!mirror) throw std::runtime_error("mirror file");
        }
        fd = open("/dev/endgame-analog-dma", O_RDWR | O_CLOEXEC | O_NOFOLLOW);
        if (fd < 0) throw std::runtime_error("open DMA");
        uint32_t format = 0;
        if (ioctl(fd, ANALOG_DMA_FORMAT, &format) ||
            (format != efm_timed::magic && format != analog_timed::magic))
            throw std::runtime_error("ESH1 endpoint required");
        auto before = dma_status(fd);
        if (!(before.status & 4) || (before.status & 256) || start.session <= before.session)
            throw std::runtime_error("requires quiescent endpoint and new session");

        QLoggingCategory::setFilterRules("*.debug=false\n*.info=false");
        cpu_set_t cpus;
        CPU_ZERO(&cpus);
        CPU_SET(2, &cpus);
        if (sched_setaffinity(0, sizeof(cpus), &cpus)) throw std::runtime_error("decoder affinity");

        const char* kind = std::getenv("ENDGAME_RF_MODE");
        const bool live_adc = kind && std::strcmp(kind, "adc") == 0;
        if (kind && !live_adc && std::strcmp(kind, "stream") != 0)
            throw std::runtime_error("RF source mode");
        if (live_adc) {
            std::signal(SIGTERM, adc_signal);
            std::signal(SIGINT, adc_signal);
        }

        AudioReturnDevice io;
        RfSourceGuard source_guard(io);
        if (live_adc && !source_guard.supported())
            throw std::runtime_error("ADC source image required");
        source_guard.off();

        audio_return::Writer<AudioReturnDevice> writer(io);
        ClockMatchedPcm<audio_return::Writer<AudioReturnDevice>> matched(writer);
        EfmLiveRecoveringAudio<decltype(matched)> pipeline(matched, start.epoch, [] {
            cpu_set_t c;
            CPU_ZERO(&c);
            CPU_SET(3, &c);
            if (sched_setaffinity(0, sizeof(c), &c)) throw std::runtime_error("output affinity");
        });

        audio_live::LiveControl live_ctrl(-40, 150);
        pipeline.set_lip_sync_ms(live_ctrl.lip_sync_ms);
        AdcTrackEvidence evidence(start.session);

        struct DtsGuard {
            decltype(pipeline)& pipe;
            dts_ld::DtsStreamExtractor dts;
            bool detected = false;
            bool reported = false;
        } dts_guard{pipeline, dts_ld::DtsStreamExtractor(), false, false};

        EfmIncremental decoder(
            [](void* p, const EfmPcmBlock& b) {
                auto* g = static_cast<DtsGuard*>(p);
                g->dts.push_efm_samples(b.samples, b.quality, 588);
                if (g->dts.stats().locked) g->detected = true;
                // Once DTS is detected, keep PCM muted even across EfmBoundary resets until adc_live_owner switches.
                if (g->detected || g->dts.stats().locked) {
                    EfmPcmBlock m = b;
                    for (auto& q : m.quality) q = 1;
                    g->pipe.audio(m);
                } else {
                    g->pipe.audio(b);
                }
            },
            [](void* p, const EfmBoundary& b) {
                auto* g = static_cast<DtsGuard*>(p);
                g->dts.reset();
                g->pipe.boundary(b);
            },
            &dts_guard, 2048);

        efm_timed::Reader reader;
        if (!reader.begin(start.session, start.epoch, start.rf_origin))
            throw std::runtime_error("reader begin");
        if (ioctl(fd, AUDIO_DMA_START_EFM, &start))
            throw std::runtime_error("start EFM");

        const auto budget = EfmPlaybackBudget::parse(std::getenv("ENDGAME_RF_SAMPLES"));
        auto progress_deadline = Clock::now() + std::chrono::seconds(10);
        auto ready_deadline = Clock::now() + std::chrono::seconds(live_adc ? 10 : budget.seconds);
        auto stream_deadline = Clock::now() + std::chrono::seconds(budget.seconds);
        while (ioctl(fd, ANALOG_DMA_READY)) {
            if (errno != EAGAIN || Clock::now() > ready_deadline)
                throw std::runtime_error("ready timeout");
            usleep(100);
        }
        if (ioctl(fd, ANALOG_DMA_FORMAT, &format) || format != efm_timed::magic)
            throw std::runtime_error("active ESH1 endpoint required");

        source_guard.select(live_adc ? 1 : 2);
        {
            std::ofstream ready(argv[4]);
            ready << "READY\n";
            if (!ready) throw std::runtime_error("ready file");
        }

        uint64_t count = 0, timing = 0, blocks = 0, peak = 0;
        uint64_t records_at_video_start = 0;
        bool video_started = false;
        bool efm_absent_reported = false;
        std::array<unsigned char, 16384> data{};

        while (!reader.ended && !(live_adc && adc_stop)) {
            if (live_ctrl.poll()) pipeline.set_lip_sync_ms(live_ctrl.lip_sync_ms);
            pipeline.publish_telemetry(live_ctrl.lip_sync_ms);

            if (!video_started && evidence.field_count() > 0) {
                video_started = true;
                records_at_video_start = count;
            }
            // Genuine analog-only LaserDiscs produce near-zero ESH1 EFM transition records,
            // whereas EFM/DTS discs in Lead-In, CAV Still, or chapter seek produce >10,000 records/s.
            const uint64_t active_efm_records = video_started ? (count - records_at_video_start) : 0;
            const bool efm_absent = !dts_guard.detected && pipeline.qualified_blocks == 0 &&
                                    evidence.field_count() >= 45 && active_efm_records < 64;
            const bool fire = (dts_guard.detected && !dts_guard.reported) ||
                              (efm_absent && !efm_absent_reported);
            if (dts_guard.detected && !dts_guard.reported) dts_guard.reported = true;
            if (efm_absent && !efm_absent_reported) efm_absent_reported = true;
            const uint32_t fl = (dts_guard.detected ? AdcTrackEvidence::kFlagDtsDetected : 0u) |
                                (efm_absent ? AdcTrackEvidence::kFlagEfmAbsent : 0u);
            evidence.update(pipeline.qualified_blocks, fl, fire);

            auto s = dma_status(fd);
            if ((s.status & 264) || s.session != start.session || s.produced < s.consumed ||
                s.produced - s.consumed > 64)
                throw std::runtime_error("DMA fault");
            if (Clock::now() >= progress_deadline) {
                pipeline.progress();
                source_guard.check();
                progress_deadline = Clock::now() + std::chrono::seconds(10);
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
            if (n != 16384 || (!live_adc && ++blocks > budget.blocks)) {
                throw std::runtime_error("short/oversize capture n=" + std::to_string(n) +
                                         " errno=" + std::to_string(errno));
            }
            if (live_adc) ++blocks;
            if (!reader.accept(
                    data.data(), data.size(),
                    [&](const unsigned char* p, size_t cnt) {
                        records.write(reinterpret_cast<const char*>(p), std::streamsize(16 * cnt));
                        if (argc == 8) mirror.write(reinterpret_cast<const char*>(p), std::streamsize(16 * cnt));
                        count += cnt;
                        if (!decoder.feed(p, 16 * cnt)) throw std::runtime_error("decoder feed");
                    },
                    [&](const audio_timing::Event& e) {
                        evidence.timing(e);
                        pipeline.timing(e);
                        const uint64_t words[] = {e.epoch, e.sequence, e.cycles, e.flags, e.edge_rf, e.field_rf, e.display_rf};
                        for (auto w : words)
                            for (unsigned i = 0; i < 8; i++) events.put(char(w >> (8 * i)));
                        timing++;
                    }))
                throw std::runtime_error("ESH1 validation");
        }

        if (live_adc && adc_stop) {
            source_guard.off();
            if (ioctl(fd, ANALOG_DMA_STOP)) throw std::runtime_error("ADC stop");
            auto stop_deadline = Clock::now() + std::chrono::seconds(2);
            while (!(dma_status(fd).status & 4)) {
                if (Clock::now() > stop_deadline) throw std::runtime_error("ADC stop timeout");
                usleep(100);
            }
            close(fd);
            fd = -1;
            std::cout << "{\"status\":\"LIVE_STOPPED\"}\n";
            return 0;
        }
        if (!decoder.finish(false)) throw std::runtime_error("decoder finish");
        pipeline.finish();
        records.flush();
        events.flush();
        if (argc == 8) {
            mirror.flush();
            if (!mirror) throw std::runtime_error("mirror write");
        }
        if (!records || !events) throw std::runtime_error("capture write");
        auto final = dma_status(fd);
        if (final.produced != blocks || final.consumed != blocks || (final.status & 264) || !count)
            throw std::runtime_error("incomplete capture");
        if (ioctl(fd, ANALOG_DMA_STOP)) throw std::runtime_error("stop");
        while (!(dma_status(fd).status & 4)) {
            if (!live_adc && Clock::now() > stream_deadline) throw std::runtime_error("stop timeout");
            usleep(100);
        }
        close(fd);
        fd = -1;
        std::cout << "{\"status\":\"CAPTURE_PASS\",\"records\":" << count
                  << ",\"timing\":" << timing
                  << ",\"blocks\":" << blocks
                  << ",\"ring_peak\":" << peak
                  << ",\"pcm_frames\":" << pipeline.frames
                  << ",\"pcm_queue_peak\":" << pipeline.peak
                  << ",\"pcm_before_eof\":" << pipeline.started_before_eof
                  << ",\"signal_breaks\":" << pipeline.breaks()
                  << ",\"reacquired\":" << pipeline.recovered()
                  << ",\"silence_frames\":" << pipeline.silence_frames
                  << ",\"decoded_frames\":" << pipeline.decoded_frames
                  << ",\"late_blocks\":" << pipeline.late_blocks
                  << ",\"discarded_blocks\":" << pipeline.discarded_blocks
                  << ",\"received_blocks\":" << pipeline.received_blocks
                  << ",\"qualified_blocks\":" << pipeline.qualified_blocks << "}\n";
        return 0;
    } catch (const std::exception& e) {
        if (fd >= 0) {
            ioctl(fd, ANALOG_DMA_STOP);
            close(fd);
        }
        std::cerr << e.what() << "\n";
        return 1;
    }
}
