// IEC 60857 LaserDisc CBS CX14 (2:1, 14 dB) stereo-linked noise reduction expander.
// Runs at 48 kHz on post-de-emphasis analog FM stereo samples (full-scale 1.0 = +/-200 kHz,
// 0.50 = +/-100 kHz max LaserDisc FM deviation, 0.25 = +/-50 kHz CX 0 dB reference).
#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>

namespace analog_cx {

class Cx14Expander {
    static constexpr double kSampleRate = 48000.0;
    // Calibrated 0 dB CX reference (+/-50 kHz = 0.25 FS sine wave equilibrium of the
    // 3-path asymmetric diode-RC detector: tau_atk/tau_rel = 30 ms / 200 ms -> 0.8342 * peak)
    static constexpr float kRefLevel = 0.20855f;
    // -14.0 dB noise floor reduction (10^(-14/20) = 0.19952623)
    static constexpr float kMinGain = 0.19952623f;
    static constexpr float kMaxGain = 1.0f;

    // 1st-order 100 Hz sidechain HPF coefficients
    float hpf_a_ = 0.0f;
    float hp_x_l_ = 0.0f, hp_y_l_ = 0.0f;
    float hp_x_r_ = 0.0f, hp_y_r_ = 0.0f;

    // CBS CX 3-path parallel envelope detector coefficients (1/30 ms, 10/30 ms, 30/200 ms)
    float atk_fast_ = 0.0f, rel_fast_ = 0.0f;
    float atk_med_  = 0.0f, rel_med_  = 0.0f;
    float atk_slow_ = 0.0f, rel_slow_ = 0.0f;

    float env_fast_ = 0.0f;
    float env_med_  = 0.0f;
    float env_slow_ = 0.0f;

    // Smooth click-free bypass crossfade (~48 ms)
    static constexpr float kMixStep = 1.0f / 2304.0f;
    bool enabled_ = false;
    float mix_ = 0.0f;
    float last_gain_ = 1.0f;

    static float tc_coeff(double tau_sec) {
        return float(1.0 - std::exp(-1.0 / (tau_sec * kSampleRate)));
    }

public:
    explicit Cx14Expander(bool enabled = false) : enabled_(enabled), mix_(enabled ? 1.0f : 0.0f) {
        hpf_a_    = float(std::exp(-2.0 * M_PI * 100.0 / kSampleRate));
        atk_fast_ = tc_coeff(0.001);
        rel_fast_ = tc_coeff(0.030);
        atk_med_  = tc_coeff(0.010);
        rel_med_  = tc_coeff(0.030);
        atk_slow_ = tc_coeff(0.030);
        rel_slow_ = tc_coeff(0.200);
    }

    void set_enabled(bool en) { enabled_ = en; }
    bool enabled() const { return enabled_; }
    float last_gain() const { return last_gain_; }

    void reset() {
        hp_x_l_ = hp_y_l_ = 0.0f;
        hp_x_r_ = hp_y_r_ = 0.0f;
        env_fast_ = env_med_ = env_slow_ = 0.0f;
        last_gain_ = enabled_ ? kMinGain : 1.0f;
    }

    // Process one stereo pair normalized to [-1.0, +1.0] (1.0 = 2^23 in 24-bit analog pipeline).
    void process(float& l, float& r, bool l_good = true, bool r_good = true) {
        const float xl = l_good ? l : 0.0f;
        const float xr = r_good ? r : 0.0f;

        // 100 Hz high-pass sidechain weighting
        hp_y_l_ = hpf_a_ * (hp_y_l_ + xl - hp_x_l_);
        hp_x_l_ = xl;
        hp_y_r_ = hpf_a_ * (hp_y_r_ + xr - hp_x_r_);
        hp_x_r_ = xr;

        // Stereo-linked full-wave rectification
        const float rect = std::max(std::fabs(hp_y_l_), std::fabs(hp_y_r_));

        // 3-path CBS CX envelope detector
        env_fast_ += ((rect > env_fast_) ? atk_fast_ : rel_fast_) * (rect - env_fast_);
        env_med_  += ((rect > env_med_)  ? atk_med_  : rel_med_)  * (rect - env_med_);
        env_slow_ += ((rect > env_slow_) ? atk_slow_ : rel_slow_) * (rect - env_slow_);

        float env = std::max(env_med_, env_slow_);
        if (env_fast_ > 1.25f * env_slow_) {
            env = std::max(env, env_fast_);
        }

        // Exact 2:1 expansion across [-14 dB, 0 dB], -14 dB floor, 0 dB ceiling
        const float target_gain = std::clamp(env / kRefLevel, kMinGain, kMaxGain);

        // Click-free crossfade between bypass (1.0) and CX14 gain
        if (enabled_) {
            if (mix_ < 1.0f) mix_ = std::min(1.0f, mix_ + kMixStep);
        } else {
            if (mix_ > 0.0f) mix_ = std::max(0.0f, mix_ - kMixStep);
        }

        const float gain = 1.0f + mix_ * (target_gain - 1.0f);
        last_gain_ = gain;
        l = xl * gain;
        r = xr * gain;
    }
};

} // namespace analog_cx
