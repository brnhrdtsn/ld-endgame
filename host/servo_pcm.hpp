// Digital PCM on the fixed 59.94 image. The fitted 50 MHz PLL and I2S
// divider give 22578125 / 512 output frames per second.
#pragma once
#include "../hps/audio_return_writer.hpp"
#include <samplerate.h>
#include "cubic_stereo.hpp"
#include "continuous_sync.hpp"
#include <algorithm>
#include <array>
#include <cmath>
#include <cstdlib>
#include <iostream>
#include <memory>
#include <string_view>

template<class Writer> class ClockMatchedPcm {
    using Sample = audio_return::Sample;
    static constexpr uint64_t output_step = 903125, input_step = 903168;
    static constexpr double ratio = double(output_step) / input_step;
public:
    PcmRateHistory history;
    DisplaySyncServo servo;
private:
    Writer& writer;
    double source_cursor = 0, step = 1 / ratio;
    uint64_t map_start = 0;
    double map_source = 0;

    std::unique_ptr<SRC_STATE, decltype(&src_delete)> converter{nullptr, src_delete};
    std::unique_ptr<CubicStereo> cubic;
    uint64_t epoch = 0, input_frames = 0, converted_frames = 0, output_frames = 0;
    std::array<uint8_t, 1024> quality{};
    bool finished = false;

    static int16_t quantize(float value) {
        return int16_t(std::clamp(std::lrintf(32768.f * value), -32768L, 32767L));
    }

    uint64_t extent() const {
        return map_start + std::llround((input_frames - map_source) / step);
    }
    uint8_t validity(uint64_t output_index) const {
        auto source = uint64_t(std::llround(map_source + (output_index - map_start) * step));
        if (source >= input_frames || input_frames - source > quality.size())
            throw std::runtime_error("PCM validity outside retained history");
        return quality[source % quality.size()];
    }
    void submit_known_mute() {
        // The FPGA gates both channels to zero for this mask, independently
        // of any future input in the sinc filter's lookahead.
        std::array<Sample, 256> zeros{};
        const auto end = extent();
        while (output_frames < end) {
            unsigned n = 0;
            while (n < zeros.size() && output_frames + n < end && !validity(output_frames + n)) ++n;
            if (!n) return;
            writer.pcm(epoch, output_frames, zeros.data(), n);
            output_frames += n;
        }
    }

    unsigned convert(const float* input, unsigned count, bool tail) {
        std::array<float, 1024> output;
        double requested = ratio * (1 + servo.ppm.load() * 1e-6);
        if (!tail && converted_frames >= output_frames && 1 / requested != step) {
            if (converter && src_set_ratio(converter.get(), requested)) throw std::runtime_error("PCM trim");
            step = 1 / requested;
            map_source = source_cursor;
            map_start = converted_frames;
            history.append(map_start, map_source, step);
        }
        unsigned produced;
        if (cubic) {
            produced = cubic->process(input, count, output.data(), output.size() / 2, step, tail);
        } else {
            SRC_DATA data{};
            data.data_in = input;
            data.input_frames = count;
            data.data_out = output.data();
            data.output_frames = output.size() / 2;
            data.end_of_input = tail;
            data.src_ratio = 1 / step;
            int error = src_process(converter.get(), &data);
            if (error) throw std::runtime_error(src_strerror(error));
            if (data.input_frames_used != count) throw std::runtime_error("partial PCM conversion");
            produced = unsigned(data.output_frames_gen);
        }
        if (tail) {
            if (extent() < converted_frames) throw std::runtime_error("PCM tail overruns extent");
            produced = unsigned(std::min<uint64_t>(produced, extent() - converted_frames));
        }
        std::array<Sample, 256> packet;
        // Physical frames ahead of the converter have already been delivered
        // by submit_known_mute. Advance over them exactly once.
        unsigned offset = unsigned(std::min<uint64_t>(produced, output_frames - converted_frames));
        while (offset < produced) {
            unsigned n = std::min<unsigned>(packet.size(), produced - offset);
            for (unsigned i = 0; i < n; ++i) {
                auto good = validity(output_frames + i);
                packet[i] = {int16_t(good & 1 ? quantize(output[2 * (offset + i)]) : 0),
                             int16_t(good & 2 ? quantize(output[2 * (offset + i) + 1]) : 0),
                             good};
            }
            writer.pcm(epoch, output_frames, packet.data(), n);
            output_frames += n;
            offset += n;
        }
        converted_frames += produced;
        source_cursor += produced * step;
        return produced;
    }

public:
    explicit ClockMatchedPcm(Writer& w) : writer(w) {}
    void begin(uint64_t e, uint64_t first, const audio_stream::ReturnFormat& format, bool audio_first) {
        if (converter || cubic || first || !audio_first || format.rate != 44100 ||
            format.source != audio_stream::Source::digital_pcm)
            throw std::runtime_error("unexpected clock-matched PCM format");
        const char* setting = std::getenv("ENDGAME_DIGITAL_RESAMPLER");
        std::string_view mode = setting ? setting : "best";
        if (mode == "cubic") {
            cubic = std::make_unique<CubicStereo>();
        } else {
            if (mode != "best" && mode != "medium") throw std::runtime_error("unknown digital resampler");
            int error = 0;
            converter.reset(src_new(mode == "best" ? SRC_SINC_BEST_QUALITY : SRC_SINC_MEDIUM_QUALITY, 2, &error));
            if (!converter) throw std::runtime_error(src_strerror(error));
        }
        std::cerr << "Digital audio resampler: " << mode << '\n';
        writer.begin(e, first, format, audio_first);
        epoch = e;
    }
    void pcm(uint64_t e, uint64_t first, const Sample* samples, unsigned n) {
        if ((!converter && !cubic) || finished || e != epoch || first != input_frames || !n || n > 256)
            throw std::runtime_error("invalid nominal PCM sequence");
        std::array<float, 512> input;
        for (unsigned i = 0; i < n; ++i) {
            const auto& s = samples[i];
            if (s.good > 3) throw std::runtime_error("invalid PCM validity");
            quality[(first + i) % quality.size()] = s.good;
            input[2 * i] = (s.good & 1 ? s.left : 0) / 32768.f;
            input[2 * i + 1] = (s.good & 2 ? s.right : 0) / 32768.f;
        }
        input_frames += n;
        convert(input.data(), n, false);
        if (!samples[n - 1].good) submit_known_mute();
    }
    void finish_rate() {
        if (finished) return;
        float zero[2]{};
        convert(zero, 1, true);
        if (output_frames != extent() || converted_frames != extent())
            throw std::runtime_error("incomplete PCM tail");
        finished = true;
    }
    uint64_t nominal_frames() const { return input_frames; }
    uint64_t emitted_frames() const { return output_frames; }
    void check() { writer.check(); }
    void mute(bool m = true) { writer.mute(m); }
    void stop() { writer.stop(); }
};
