#pragma once

#include "audio_tbc.hpp"
#include <cmath>
#include <numbers>
#include <stdexcept>
#include <string_view>

namespace analog_live {

enum class Quality { best, medium, cubic };

inline Quality quality(std::string_view value) {
    if (value == "best") return Quality::best;
    if (value == "medium") return Quality::medium;
    if (value == "cubic") return Quality::cubic;
    throw std::invalid_argument("unknown analog resampler");
}

// The live ADC advances by exactly 160/147 input samples per output sample.
// Phase zero is centered at window[31], as in the original audio TBC kernel.
class Resampler {
    static constexpr int scale = 1 << 21;
    using Row = std::array<int32_t,64>;
    std::array<Row,147> phases{};
    Quality mode;

    static void medium(Row& row, double mu) {
        constexpr unsigned taps = 32;
        constexpr double cutoff = 20'000.0 / 48'000;
        constexpr double pi = std::numbers::pi;
        std::array<double,taps> weights{};
        double total = 0;
        for (unsigned i=0; i<taps; ++i) {
            double t = double(i) - 15 - mu;
            double angle = 2*pi*i/(taps-1);
            double window = .42 - .5*std::cos(angle) + .08*std::cos(2*angle);
            double sinc = t == 0 ? 2*cutoff : std::sin(2*pi*cutoff*t)/(pi*t);
            weights[i] = sinc*window;
            total += weights[i];
        }
        int sum = 0;
        for (unsigned i=0; i<taps; ++i) {
            row[i+16] = int32_t(std::lround(weights[i]*scale/total));
            sum += row[i+16];
        }
        row[31] += scale-sum;
    }

    template<unsigned first, unsigned count>
    static audio_tbc::PCM dot(const Row& row, const audio_tbc::PCM* samples, unsigned good) {
        int64_t left = 0, right = 0;
        for (unsigned i=first; i<first+count; ++i) {
            left += int64_t(samples[i].left)*row[i];
            right += int64_t(samples[i].right)*row[i];
        }
        auto quant=[](int64_t v) {return int16_t(std::clamp<int64_t>((v+(scale/2))>>21,-32768,32767));};
        return {good&1 ? quant(left) : int16_t(0), good&2 ? quant(right) : int16_t(0), uint8_t(good)};
    }
public:
    Resampler(const audio_tbc::Coefficients& table, Quality selected) : mode(selected) {
        for (unsigned p=0; p<phases.size(); ++p) {
            unsigned fraction = (p<<20)/147;
            auto& row = phases[p];
            double f = fraction/double(1<<20);
            if (mode == Quality::best) {
                auto& order = table[fraction>>16];
                int64_t sub = fraction & 65535;
                for (unsigned k=0; k<64; ++k) {
                    int64_t c = order[3][k];
                    for (int j=2; j>=0; --j) c = ((c*sub+32768)>>16)+order[j][k];
                    row[k] = int32_t(c);
                }
            } else if (mode == Quality::medium) {
                medium(row, f);
            } else {
                row[30] = int32_t(std::lround(-f*(f-1)*(f-2)*scale/6));
                row[32] = int32_t(std::lround(-(f+1)*f*(f-2)*scale/2));
                row[33] = int32_t(std::lround((f+1)*f*(f-1)*scale/6));
                row[31] = scale-row[30]-row[32]-row[33];
            }
        }
    }

    audio_tbc::PCM sample(unsigned phase, const audio_tbc::PCM* window, unsigned good) const {
        if (phase >= phases.size()) throw std::out_of_range("resampler phase");
        const auto& row = phases[phase];
        if (mode == Quality::best) return dot<0,64>(row,window,good);
        if (mode == Quality::medium) return dot<16,32>(row,window,good);
        return dot<30,4>(row,window,good);
    }
};

// Preserve the 64-input-frame validity window separately for each channel.
struct ValidHistory {
    uint64_t left = 0, right = 0;
    void push(unsigned mask) {
        left = (left<<1) | (mask&1);
        right = (right<<1) | ((mask>>1)&1);
    }
    unsigned mask() const {return unsigned(left==UINT64_MAX) | (unsigned(right==UINT64_MAX)<<1);}
};

} // namespace analog_live
