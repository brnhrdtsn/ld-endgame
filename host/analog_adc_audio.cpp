// Continuous NTSC analog FM audio from the live ADC to the HDMI PCM return.
#define ENDGAME_ANALOG_LIBRARY
#include "hps_analog_bench.cpp"
#include "analog_audio_first.hpp"
#include "analog_dma_buffer.hpp"
#include "adc_track_evidence.hpp"
#include "audio_return_device.hpp"
#include "rf_source_guard.hpp"
#include "../hps/analog_timed_batch.hpp"
#include "../hps/analog_live_resampler.hpp"
#include "../hps/cx_expander.hpp"
#include "../hps/audio_live_telemetry.hpp"
#include "../hps/linux/analog_dma_uapi.h"
#include <cmath>
#include <csignal>
#include <sstream>
#include <sys/ioctl.h>
#include <system_error>

static volatile std::sig_atomic_t stopping = 0;
static void request_stop(int) { stopping = 1; }

struct DmaDevice {
    int fd = open("/dev/endgame-analog-dma", O_RDWR | O_CLOEXEC | O_NOFOLLOW);
    DmaDevice() {
        if (fd < 0) throw std::system_error(errno, std::generic_category(), "open analog DMA");
    }
    ~DmaDevice() { close(fd); }
};

// Read FPGA VBI Programme Status Code (lines 16 of Field 0/1) from sysfs.
// Holds current CX state across brief VBI dropouts (up to ~3 s = 12 polls @ 250 ms)
// so a scratch never causes a +14 dB hiss burst, and decays to OFF if active VBI
// advances for >3 s without any 0x8DCxxx CX flag (early non-CX CAV discs).
struct VbiCxTracker {
    unsigned last_seq = 0;
    bool have_seq = false;
    unsigned dropout_polls = 0;
    unsigned active_no_status_polls = 0;

    int poll() {
        std::ifstream f("/sys/class/misc/endgame-audio-return/device/vbi");
        if (!f) return -1;
        unsigned seq = 0, mask = 0, f0_16 = 0, f0_17 = 0, f0_18 = 0, f1_16 = 0, f1_17 = 0, f1_18 = 0;
        if (!(f >> std::hex >> seq >> mask >> f0_16 >> f0_17 >> f0_18 >> f1_16 >> f1_17 >> f1_18))
            return -1;
        const bool seq_advanced = !have_seq || (seq != last_seq);
        have_seq = true;
        last_seq = seq;
        if (mask == 0) {
            // Brief VBI dropout or idle: hold current CX state for up to 12 polls (3.0 s)
            if (++dropout_polls >= 12u) return 0;
            return -1;
        }
        dropout_polls = 0;
        const unsigned words[2] = { (mask & 1u) ? f0_16 : 0u, (mask & 8u) ? f1_16 : 0u };
        for (unsigned w : words) {
            if ((w & 0xFFF000u) == 0x8DC000u) {
                active_no_status_polls = 0;
                return 1;
            }
        }
        for (unsigned w : words) {
            if ((w & 0xFFF000u) == 0x8BA000u) {
                active_no_status_polls = 0;
                return 0;
            }
        }
        if (seq_advanced && ++active_no_status_polls >= 12u) {
            return 0;
        }
        return -1;
    }
};

// The ADC runs continuously at 40 MHz. Its decoder produces exact 48 kHz stereo
// even when video sync is missing. Advance using the exact FPGA 44.1 kHz PLL
// step: (48,000 / 44,097.900390625) = (160 * 903168) / (147 * 903125) = 9,633,792 / 8,850,625.
class LivePcm {
    static constexpr uint64_t kStepNum = 9633792ULL;
    static constexpr uint64_t kStepDen = 8850625ULL;
    using Return = audio_return::Writer<AudioReturnDevice>;
    analog_live::Resampler filter;
    analog_live::ValidHistory validity;
    analog_cx::Cx14Expander cx;
    audio_live::StereoChannelRouter router;
    audio_live::StereoDelayLine delay;
    audio_live::TelemetryPublisher& telemetry;
    AnalogAudioFirst<Return> output;
    std::array<audio_tbc::PCM,128> history{};
    std::array<audio_return::Sample,256> packet{};
    uint64_t input = 0, position = 31, frames = 0, frac_num = 0;
    unsigned count = 0;
    static int16_t f2s16(float v) {
        long q = std::lround(double(v) * 32768.0);
        return int16_t(std::clamp(q, -32768L, 32767L));
    }
public:
    int left_peak = 0, right_peak = 0;
    uint64_t valid = 0;
    LivePcm(Return& sink, uint64_t epoch, const audio_tbc::Coefficients& table,
            analog_live::Quality quality, bool cx_enabled,
            audio_live::ChannelMode ch_mode, int lip_sync_ms,
            audio_live::TelemetryPublisher& tel)
        : filter(table, quality), cx(cx_enabled), router(ch_mode),
          delay(44100, lip_sync_ms, 40), telemetry(tel),
          output(sink, epoch, false, []{pin(3);}, 5) {}
    void set_cx(bool en) { cx.set_enabled(en); }
    bool cx_enabled() const { return cx.enabled(); }
    float cx_gain() const { return cx.last_gain(); }
    void set_channel_mode(audio_live::ChannelMode m) { router.set_mode(m); }
    audio_live::ChannelMode channel_mode() const { return router.mode(); }
    void set_lip_sync_ms(int ms) { delay.set_delay_ms(ms); }
    uint64_t submitted() const { return frames - count; }
    void push(Sample l, Sample r) {
        float fl = float(l.v) / 8388608.0f;
        float fr = float(r.v) / 8388608.0f;
        bool lg = l.good, rg = r.good;
        cx.process(fl, fr, lg, rg);
        router.process(fl, fr, lg, rg);
        size_t i = input++ % 64;
        history[i] = history[i+64] = {f2s16(fl), f2s16(fr),
                                     uint8_t(unsigned(lg) | (unsigned(rg)<<1))};
        validity.push(history[i].good);
        if (input <= position+33) return;
        uint64_t use_pos = position;
        unsigned phase = unsigned((frac_num * 147ULL + kStepDen / 2ULL) / kStepDen);
        if (phase >= 147u) {
            phase -= 147u;
            ++use_pos;
        }
        uint64_t first = use_pos-31;
        auto pcm = filter.sample(phase, history.data()+first%64, validity.mask());
        auto out_s = delay.process({pcm.left, pcm.right, pcm.good});
        valid += out_s.good == 3;
        left_peak = std::max(left_peak, std::abs(int(out_s.left)));
        right_peak = std::max(right_peak, std::abs(int(out_s.right)));
        telemetry.observe_pcm(out_s.left, out_s.right);
        packet[count++] = out_s;
        ++frames;
        if (count == packet.size()) {
            output.pcm(frames-count, packet.data(), count);
            count = 0;
        }
        frac_num += kStepNum;
        position += frac_num / kStepDen;
        frac_num %= kStepDen;
    }
};

int main(int argc, char** argv) {
    try {
        if (argc != 7) throw std::invalid_argument("analog-adc session epoch origin ready coeff.bin coeff.txt");
        analog_dma_start start{std::stoull(argv[1]), std::stoull(argv[2]), std::stoull(argv[3])};
        std::signal(SIGTERM, request_stop);
        std::signal(SIGINT, request_stop);
        Config config(argv[5]);
        audio_tbc::Coefficients coeff{};
        std::ifstream file(argv[6]);
        for (auto& phase : coeff) for (auto& order : phase) for (auto& c : order)
            if (!(file >> c)) throw std::runtime_error("invalid resampler coefficients");
        pin(2);
        Pipeline decoder(config, true, 3);
        analog_timed::Reader reader;
        AdcTrackEvidence evidence(start.session);
        if (!reader.begin(start.session,start.epoch,start.rf_origin)) throw std::runtime_error("analog session");
        AudioReturnDevice io;
        RfSourceGuard guard(io);
        guard.off();
        audio_return::Writer<AudioReturnDevice> sink(io);
        const char* setting = std::getenv("ENDGAME_ANALOG_RESAMPLER");
        std::string_view mode = setting ? setting : "best";
        const char* cx_env = std::getenv("ENDGAME_ANALOG_CX");
        std::string_view cx_mode = cx_env ? cx_env : "auto";
        const bool cx_auto = (cx_mode == "auto");
        const bool cx_init = (cx_mode == "on");
        if (!cx_auto && !cx_init && cx_mode != "off")
            throw std::runtime_error("unknown ENDGAME_ANALOG_CX (expected off, on, or auto)");
        audio_live::LiveControl live_ctrl(-40, 150);
        audio_live::TelemetryPublisher telemetry;
        LivePcm pcm(sink, start.epoch, coeff, analog_live::quality(mode), cx_init,
                    live_ctrl.analog_channel, live_ctrl.lip_sync_ms, telemetry);
        std::cerr << "Analog audio resampler: " << mode << ", CX14: " << cx_mode
                  << ", channel: " << audio_live::channel_mode_name(live_ctrl.analog_channel)
                  << ", lip_sync_ms: " << live_ctrl.lip_sync_ms << '\n';
        DmaDevice dma;
        guard.select(1);
        if (ioctl(dma.fd, ANALOG_DMA_START_TIMED, &start))
            throw std::system_error(errno, std::generic_category(), "start ASH1 DMA");
        auto deadline = Clock::now()+std::chrono::seconds(3);
        while (ioctl(dma.fd, ANALOG_DMA_READY)) {
            if (errno != EAGAIN || Clock::now() > deadline) throw std::runtime_error("analog DMA ready timeout");
            usleep(100);
        }
        uint32_t format = 0;
        if (ioctl(dma.fd, ANALOG_DMA_FORMAT, &format) || format != analog_timed::magic)
            throw std::runtime_error("active ASH1 endpoint required");
        bool pinned = false;
        AnalogDmaBuffer queue([&](unsigned char* data) {
            if (stopping) return 0;
            if (!pinned) {
                pin(1);
                sched_param policy{};
                policy.sched_priority = 10;
                if (sched_setscheduler(0, SCHED_RR, &policy)) throw std::runtime_error("DMA reader scheduling");
                pinned = true;
            }
            int n = read(dma.fd, data, 16384);
            if (n < 0 && errno != EAGAIN && errno != EINTR)
                throw std::system_error(errno, std::generic_category(), "analog DMA read");
            return n;
        }, 100);
        std::array<uint32_t,4080> words{};
        auto audio = [&](const unsigned char* p, size_t n) {
            for (size_t i=0; i<n; ++i) words[i] = analog_wire::get(p+4*i,4);
            decoder.block_common(words.data(), n, nullptr, false);
            for (size_t i=0; i<decoder.l.size(); ++i) pcm.push(decoder.l[i],decoder.r[i]);
        };
        auto progress = Clock::now();
        auto next_vbi_poll = Clock::now();
        VbiCxTracker vbi_cx_tracker;
        while (!stopping) {
            auto block = queue.next();
            if (!block) {
                if (stopping) break;
                throw std::runtime_error("live analog DMA ended");
            }
            if (!analog_timed::accept_batched(reader, block, 16384, audio,
                    [&](const audio_timing::Event& e){ evidence.timing(e); }))
                throw std::runtime_error("ASH1 block validation");
            queue.release();
            evidence.update();
            if (cx_auto && Clock::now() >= next_vbi_poll) {
                int vbi_cx = vbi_cx_tracker.poll();
                if (vbi_cx >= 0) pcm.set_cx(vbi_cx == 1);
                next_vbi_poll = Clock::now() + std::chrono::milliseconds(250);
            }
            if (live_ctrl.poll()) {
                pcm.set_channel_mode(live_ctrl.analog_channel);
                pcm.set_lip_sync_ms(live_ctrl.lip_sync_ms);
            }
            if (telemetry.enabled()) {
                audio_live::TelemetryPublisher::Snapshot ts{};
                ts.source = "analog";
                ts.mode = "pcm";
                ts.rate = 44100;
                ts.analog_channel = audio_live::channel_mode_name(live_ctrl.analog_channel);
                ts.lip_sync_ms = live_ctrl.lip_sync_ms;
                ts.cx_enabled = pcm.cx_enabled();
                const float g = std::max(pcm.cx_gain(), 1e-4f);
                ts.cx_gain_db = std::clamp(20.0 * std::log10(double(g)), -14.0, 0.0);
                ts.codec = (live_ctrl.analog_channel == audio_live::ChannelMode::Left) ? "Analog FM Left (Ch 1)" :
                           (live_ctrl.analog_channel == audio_live::ChannelMode::Right) ? "Analog FM Right (Ch 2)" :
                           "Analog FM Stereo";
                ts.locked = true;
                ts.frames_ok = pcm.valid;
                ts.errors = io.read(14);
                telemetry.maybe_publish(ts);
            }
            if (reader.sequence == 1) {
                std::ofstream ready(argv[4]);
                if (!(ready << "READY\n")) throw std::runtime_error("write analog ready file");
            }
            if (Clock::now() >= progress) {
                guard.check();
                std::cerr << "live analog frames=" << pcm.submitted() << " valid=" << pcm.valid
                          << " peak_lr=" << pcm.left_peak << "," << pcm.right_peak
                          << " cx=" << (pcm.cx_enabled() ? "on" : "off")
                          << " dma_backlog=" << queue.queued() << " return_faults=" << io.read(14) << '\n';
                pcm.left_peak = pcm.right_peak = 0;
                progress = Clock::now()+std::chrono::seconds(5);
            }
        }
        guard.off();
        if (ioctl(dma.fd, ANALOG_DMA_STOP)) throw std::runtime_error("analog DMA stop");
        return 0;
    } catch (const std::exception& error) {
        std::cerr << "live analog: " << error.what() << '\n';
        return 1;
    }
}
