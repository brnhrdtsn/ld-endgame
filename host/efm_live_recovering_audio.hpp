// Live ADC/stream EFM recovering audio with DisplaySyncServo, StereoDelayLine
// click-free lip-sync (-40..+150 ms without negative-shift late_blocks mute),
// and thread-safe TelemetryPublisher VU/health metrics.
#pragma once
#include "efm_recovery_timeline.hpp"
#include "../hps/audio_return_writer.hpp"
#include "../hps/audio_timing_events.hpp"
#include "../hps/audio_live_telemetry.hpp"
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <condition_variable>
#include <exception>
#include <iostream>
#include <mutex>
#include <thread>

template<class Sink> class EfmLiveRecoveringAudio {
    static constexpr int kNominalDelayMs = 40;
    static constexpr int64_t kNominalDelayFrames = 1764; // 40 ms @ 44.1 kHz
    Sink& sink;
    uint64_t epoch;
    void (*setup)();
    std::array<EfmPcmBlock, 64> queue{};
    unsigned rd = 0, size = 0;
    const unsigned startup_sections;
    std::mutex mutex;
    std::condition_variable changed;
    std::thread worker;
    bool ended = false, cancelled = false, have = false, stamp = false;
    int32_t base = 0, last_section = 0;
    uint64_t generation = 0, latest_cycles = 0, stamp_cycles = 0, stamp_frame = 0;
    bool aligning = true;
    int stable = 0;
    int64_t origin = 0, projected = 0;
    uint64_t first_display = 0, last_display = 0, prefix = 0;
    audio_live::StereoDelayLine delay_{44100, 0, kNominalDelayMs};
    audio_live::TelemetryPublisher telemetry_;
    uint64_t concealed_samples_ = 0, error_samples_ = 0;
    std::exception_ptr error;
    EfmRecoveryTimeline timeline;

    // Only use the first refresh of a new RF field, after initial display-buffer fills.
    // Compensates for the 40 ms StereoDelayLine cushion so 0 ms lip-sync matches HDMI video.
    void observe(const audio_timing::Event& e) {
        if (!aligning || !(e.flags & 4) || !e.display_rf || e.display_rf == last_display) return;
        last_display = e.display_rf;
        if (!first_display) first_display = e.cycles;
        if (!stamp || !size || e.cycles < stamp_cycles || e.cycles - first_display < 9600000) return;
        const auto& first = queue[rd];
        for (unsigned i = 1; i < size; i++) {
            const auto& a = queue[(rd + i - 1) % queue.size()];
            const auto& b = queue[(rd + i) % queue.size()];
            if (!a.section_rf_good || !b.section_rf_good || b.section_time != a.section_time + 1 ||
                a.generation != b.generation)
                continue;
            const double x = double(a.section_rf) + a.section_fraction * .25;
            const double y = double(b.section_rf) + b.section_fraction * .25;
            if (x > e.display_rf || e.display_rf >= y || y - x < 522666 || y - x > 544000) continue;
            const double cursor = stamp_frame * (903168. / 903125.) + (e.cycles - stamp_cycles) * (44100. / 80000000.);
            const double media = ((int64_t(a.section_time) - first.section_time) + (e.display_rf - x) / (y - x)) * 588 +
                                 666 + ((e.flags & 64) ? 61 : 60);
            auto guess = std::llround(cursor - media - double(kNominalDelayFrames));
            stable = (stable && std::abs(guess - projected) <= 44) ? stable + 1 : 1;
            projected = guess;
            if (stable >= 3) {
                origin = guess;
                base = first.section_time;
                aligning = false;
                prefix = frames;
                std::cerr << "AV_ALIGN origin=" << origin << " primed=" << frames << " base=" << base << " mode=display\n";
            }
            return;
        }
    }

    uint64_t silence_limit() const {
        if (!stamp || latest_cycles < stamp_cycles) return 0;
        const double physical = stamp_frame + (latest_cycles - stamp_cycles) * (22578125. / 512 / 80000000);
        const double n = sink.history.source_at(physical) + 1536;
        if (!std::isfinite(n) || n < 0) return 0;
        if (n > double(UINT64_MAX)) throw std::runtime_error("recovery clock overflow");
        return uint64_t(n);
    }

    void run() {
        bool active = false;
        try {
            if (setup) setup();
            EfmPcmBlock first;
            {
                std::unique_lock lock(mutex);
                changed.wait(lock, [&] { return size >= startup_sections || ended || cancelled; });
                if (cancelled || !size) return;
                first = queue[rd];
                base = first.section_time;
                std::cerr << "AV_ORIGIN section=" << base << " generation=" << first.generation << "\n";
                if (!ended) started_before_eof = true;
            }
            audio_stream::ReturnFormat format;
            format.source = audio_stream::Source::digital_pcm;
            format.rate = 44100;
            sink.begin(epoch, 0, format, true);
            active = true;
            std::array<audio_return::Sample, 256> initial{};
            sink.pcm(epoch, 0, initial.data(), 256);
            {
                std::lock_guard lock(mutex);
                frames = silence_frames = 256;
            }
            sink.mute(false);
            for (;;) {
                std::array<audio_return::Sample, 256> packet{};
                unsigned n = 0;
                bool silent = true, done = false;
                {
                    std::unique_lock lock(mutex);
                    for (;;) {
                        if (cancelled || (!size && ended)) {
                            done = true;
                            break;
                        }
                        if (aligning) {
                            if (size >= 48 || ended) {
                                origin = int64_t(frames);
                                base = queue[rd].section_time;
                                aligning = false;
                                prefix = frames;
                                std::cerr << "AV_ALIGN origin=" << origin << " primed=" << frames
                                          << " base=" << base << " mode=fallback\n";
                            } else if ((!stamp && frames < 1024) || (stamp && silence_limit() >= frames + 256)) {
                                n = 256;
                                break;
                            } else {
                                changed.wait(lock);
                                continue;
                            }
                        }
                        while (size) {
                            const auto& b = queue[rd];
                            const int64_t first_idx = (int64_t(b.section_time) - base) * 588 + origin;
                            if (first_idx + 588 <= int64_t(frames)) {
                                rd = (rd + 1) % queue.size();
                                --size;
                                if (frames != prefix) ++late_blocks;
                                continue;
                            }
                            if (first_idx <= int64_t(frames)) {
                                unsigned offset = unsigned(int64_t(frames) - first_idx);
                                n = std::min(256U, 588 - offset);
                                silent = false;
                                for (unsigned k = 0; k < n; k++) {
                                    unsigned j = 2 * (offset + k);
                                    packet[k] = {
                                        b.samples[j],
                                        b.samples[j + 1],
                                        uint8_t((!(b.quality[j] & 1)) | ((!(b.quality[j + 1] & 1)) << 1))
                                    };
                                    if ((b.quality[j] & 2) || (b.quality[j + 1] & 2)) ++concealed_samples_;
                                    if ((b.quality[j] & 1) || (b.quality[j + 1] & 1)) ++error_samples_;
                                }
                                if (offset + n == 588) {
                                    rd = (rd + 1) % queue.size();
                                    --size;
                                }
                                break;
                            }
                            break;
                        }
                        if (n) break;
                        if (stamp) {
                            auto limit = silence_limit();
                            if (size) {
                                int64_t next_first = (int64_t(queue[rd].section_time) - base) * 588 + origin;
                                if (next_first > 0) limit = std::min(limit, uint64_t(next_first));
                            }
                            int64_t next_first = size ? ((int64_t(queue[rd].section_time) - base) * 588 + origin) : -1;
                            if (limit > frames &&
                                (limit - frames >= 256 || (size && next_first > 0 && limit == uint64_t(next_first)))) {
                                n = unsigned(std::min<uint64_t>(256, limit - frames));
                                break;
                            }
                        }
                        if (ended) {
                            tail_discarded += size;
                            rd = size = 0;
                            done = true;
                            break;
                        }
                        changed.wait(lock);
                    }
                    if (!done && n > 0) {
                        for (unsigned k = 0; k < n; ++k) {
                            packet[k] = delay_.process(packet[k]);
                            if (!silent) {
                                telemetry_.observe_pcm(packet[k].left, packet[k].right);
                            }
                        }
                    }
                    if (!ended && !done) started_before_eof = true;
                }
                if (done) break;
                sink.pcm(epoch, frames, packet.data(), n);
                {
                    std::lock_guard lock(mutex);
                    frames += n;
                    if (silent) {
                        silence_frames += n;
                        if (!aligning && frames == prefix + n) prefix = frames;
                    } else {
                        decoded_frames += n;
                    }
                }
            }
            bool drain;
            {
                std::lock_guard lock(mutex);
                drain = !cancelled;
            }
            if (drain) sink.finish_rate();
            if (drain) {
                for (int k = 0; k < 15; k++) {
                    std::this_thread::sleep_for(std::chrono::milliseconds(10));
                    sink.check();
                }
            }
            sink.mute();
            sink.stop();
        } catch (...) {
            {
                std::lock_guard lock(mutex);
                std::cerr << "recovery output stopped frames=" << frames << " silence=" << silence_frames
                          << " stamp=" << stamp << " limit=" << silence_limit() << "\n";
            }
            if (active) {
                try {
                    sink.mute();
                    sink.stop();
                } catch (...) {}
            }
            std::lock_guard lock(mutex);
            error = std::current_exception();
        }
    }

public:
    uint64_t received_blocks = 0, qualified_blocks = 0;
    uint64_t frames = 0, decoded_frames = 0, silence_frames = 0, late_blocks = 0, discarded_blocks = 0, tail_discarded = 0;
    unsigned peak = 0;
    bool started_before_eof = false;

    EfmLiveRecoveringAudio(Sink& s, uint64_t e, void (*f)() = nullptr, unsigned startup_blocks = 4)
        : sink(s), epoch(e), setup(f), startup_sections(startup_blocks) {
        if (!e) throw std::runtime_error("zero audio epoch");
        if (!startup_sections || startup_sections > queue.size())
            throw std::runtime_error("invalid EFM startup depth");
        worker = std::thread([this] { run(); });
    }

    ~EfmLiveRecoveringAudio() {
        if (worker.joinable()) {
            {
                std::lock_guard lock(mutex);
                cancelled = true;
            }
            changed.notify_all();
            worker.join();
        }
    }

    void set_lip_sync_ms(int ms) {
        std::lock_guard lock(mutex);
        delay_.set_delay_ms(ms);
    }

    void publish_telemetry(int ms) {
        if (!telemetry_.enabled()) return;
        audio_live::TelemetryPublisher::Snapshot ts{};
        {
            std::lock_guard lock(mutex);
            ts.source = "digital";
            ts.mode = "pcm";
            ts.rate = 44100;
            ts.lip_sync_ms = ms;
            ts.codec = "EFM Digital PCM 44.1 kHz";
            ts.locked = !aligning;
            ts.frames_ok = qualified_blocks;
            ts.errors = error_samples_;
            ts.extra_errors = concealed_samples_;
            ts.extra_label = "concealed";
        }
        telemetry_.maybe_publish(ts);
    }

    void boundary(const EfmBoundary& b) {
        std::lock_guard lock(mutex);
        if (error) std::rethrow_exception(error);
        timeline.boundary(b);
        if (generation) {
            discarded_blocks += size;
            rd = size = 0;
            have = false;
            if (b.reason == EFM_METADATA_BREAK || timeline.breaks <= 4 || timeline.breaks % 256 == 0)
                std::cerr << "EFM audio break reason=" << b.reason << " generation=" << b.generation
                          << " rf=" << b.source << " submitted=" << frames << " silence_limit=" << silence_limit() << "\n";
        }
        if (b.reason == EFM_CLOCK_HOLD) aligning = true;
        sink.servo.reset();
        generation = b.generation;
        if (aligning) {
            stable = 0;
            first_display = last_display = 0;
        }
        changed.notify_one();
    }

    void timing(const audio_timing::Event& e) {
        std::lock_guard lock(mutex);
        if (error) std::rethrow_exception(error);
        if (e.epoch != epoch || e.cycles < latest_cycles)
            throw std::runtime_error("recovery timing epoch/order");
        latest_cycles = e.cycles;
        observe(e);
        if (stamp && !aligning) {
            if ((e.flags & 4) && !e.startup()) {
                double physical = stamp_frame + (e.cycles - stamp_cycles) * (22578125. / 512 / 80000000);
                sink.servo.display(e.cycles, e.display_rf, physical, (e.flags & 64) != 0);
            }
            sink.servo.update(e.cycles, base, origin + kNominalDelayFrames, sink.history);
        }
        if (e.startup()) {
            if (stamp || !(e.flags & 0x10000) || e.field_rf > e.cycles)
                throw std::runtime_error("unqualified audio startup stamp");
            stamp = true;
            stamp_cycles = e.field_rf;
            stamp_frame = e.display_rf;
            std::cerr << "audio startup cycles=" << stamp_cycles << " frame=" << stamp_frame << "\n";
        }
        changed.notify_one();
    }

    void audio(const EfmPcmBlock& b) {
        std::lock_guard lock(mutex);
        if (error) std::rethrow_exception(error);
        if (ended || cancelled) throw std::runtime_error("closed audio recovery");
        for (auto q : b.quality)
            if (q > 3) throw std::runtime_error("audio recovery quality");
        ++received_blocks;
        if (b.section_rf_good) ++qualified_blocks;
        if (received_blocks <= 4)
            std::cerr << "EFM PCM section=" << b.section_time << " rf=" << b.section_rf
                      << " qualified=" << b.section_rf_good << " generation=" << b.generation << "\n";
        auto before = timeline.recovered;
        if (!timeline.audio(b)) return;
        if (timeline.recovered != before)
            std::cerr << "EFM reacquired generation=" << b.generation << " section=" << b.section_time
                      << " rf=" << b.section_rf << "\n";
        if (have && int64_t(b.section_time) != int64_t(last_section) + 1)
            throw std::runtime_error("unmarked PCM discontinuity");
        if (size == queue.size()) throw std::runtime_error("audio recovery queue overflow");
        if (b.section_rf_good) sink.servo.anchor(double(b.section_rf) + b.section_fraction * .25, b.section_time);
        if (!aligning && stamp) sink.servo.update(latest_cycles, base, origin + kNominalDelayFrames, sink.history);
        last_section = b.section_time;
        have = true;
        queue[(rd + size) % queue.size()] = b;
        ++size;
        peak = std::max(peak, size);
        changed.notify_one();
    }

    void progress() {
        std::lock_guard lock(mutex);
        std::cerr << "audio_progress frames=" << frames
                  << " servo_ppm=" << sink.servo.ppm.load()
                  << " sync_observations=" << sink.servo.observations
                  << " decoded=" << decoded_frames
                  << " silence=" << silence_frames
                  << " breaks=" << timeline.breaks
                  << " metadata_breaks=" << timeline.metadata_breaks
                  << " reacquired=" << timeline.recovered
                  << " queue=" << size
                  << " core_cycles=" << latest_cycles << "\n";
    }

    void finish() {
        {
            std::lock_guard lock(mutex);
            ended = true;
        }
        changed.notify_all();
        worker.join();
        if (error) std::rethrow_exception(error);
    }

    uint64_t breaks() const { return timeline.breaks; }
    uint64_t recovered() const { return timeline.recovered; }
};
