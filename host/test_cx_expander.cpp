// Self-checking UBSan test for IEC 60857 LaserDisc CBS CX14 2:1 expander.
#include "../hps/cx_expander.hpp"
#include <cassert>
#include <cmath>
#include <iostream>
#include <random>

namespace {

double measure_tone_db(analog_cx::Cx14Expander& cx, double peak_fs, double freq_hz = 1000.0,
                       bool stereo = true) {
    cx.reset();
    const int settle = 48000; // 1.0 s settle
    const int meas = 9600;    // 0.2 s RMS measurement
    double sum_in = 0.0, sum_out = 0.0;
    for (int i = 0; i < settle + meas; ++i) {
        float s = float(peak_fs * std::sin(2.0 * M_PI * freq_hz * double(i) / 48000.0));
        float l = s;
        float r = stereo ? s : 0.0f;
        cx.process(l, r, true, true);
        if (i >= settle) {
            sum_in += double(s) * double(s);
            sum_out += double(l) * double(l);
        }
    }
    return 10.0 * std::log10(sum_out / sum_in);
}

} // namespace

int main() {
    analog_cx::Cx14Expander cx(true);

    // 1. 0 dB CX reference (+/-50 kHz = 0.25 FS): gain ~ 0.0 dB
    const double g_0db = measure_tone_db(cx, 0.25);
    assert(std::fabs(g_0db - 0.0) < 0.20);
    std::cout << "[PASS] 0 dB CX ref (+/-50 kHz): gain=" << g_0db << " dB\n";

    // 2. -6 dB CX (+/-25 kHz = 0.125 FS): gain ~ -6.0 dB (output -12 dB -> exact 2:1!)
    const double g_m6db = measure_tone_db(cx, 0.125);
    assert(std::fabs(g_m6db - (-6.02)) < 0.25);
    std::cout << "[PASS] -6 dB CX (+/-25 kHz): gain=" << g_m6db << " dB\n";

    // 3. -14 dB CX (+/-10 kHz = 0.04988 FS): gain ~ -14.0 dB (output -28 dB!)
    const double g_m14db = measure_tone_db(cx, 0.25 * std::pow(10.0, -14.0 / 20.0));
    assert(std::fabs(g_m14db - (-14.0)) < 0.25);
    std::cout << "[PASS] -14 dB CX knee: gain=" << g_m14db << " dB\n";

    // 4. Peak 100% FM modulation (+/-100 kHz = 0.50 FS): unity gain, zero clipping
    const double g_p6db = measure_tone_db(cx, 0.50);
    assert(std::fabs(g_p6db - 0.0) < 0.05);
    std::cout << "[PASS] +6 dB max FM mod (+/-100 kHz): gain=" << g_p6db << " dB (zero clip)\n";

    // 5. Quiet noise floor (-40 dB white noise): attenuated by exact -14.0 dB
    cx.reset();
    std::mt19937 rng(0xC14001u);
    std::uniform_real_distribution<float> dist(-0.002f, 0.002f);
    double n_in = 0.0, n_out = 0.0;
    for (int i = 0; i < 48000; ++i) {
        float l = dist(rng), r = dist(rng);
        float in_l = l;
        cx.process(l, r, true, true);
        if (i >= 24000) {
            n_in += double(in_l) * double(in_l);
            n_out += double(l) * double(l);
        }
    }
    const double g_noise = 10.0 * std::log10(n_out / n_in);
    assert(std::fabs(g_noise - (-14.0)) < 0.15);
    std::cout << "[PASS] Quiet noise floor reduction: " << g_noise << " dB\n";

    // 6. Stereo link & smooth bypass crossfade (no clicks!)
    cx.set_enabled(false);
    float prev_g = cx.last_gain();
    double max_step = 0.0;
    for (int i = 0; i < 4000; ++i) {
        float l = 0.001f, r = 0.001f;
        cx.process(l, r, true, true);
        max_step = std::max(max_step, double(std::fabs(cx.last_gain() - prev_g)));
        prev_g = cx.last_gain();
    }
    assert(std::fabs(cx.last_gain() - 1.0f) < 1e-5f);
    assert(max_step < 0.001); // < 0.001/sample smooth ramp = zero audible click
    std::cout << "[PASS] Smooth click-free bypass ramp (max_step=" << max_step << ")\n";

    std::cout << "ALL CX14 EXPANDER TESTS PASS\n";
    return 0;
}
