#pragma once
#include <array>
#include <cstdint>
#include <stdexcept>

// Four-point Lagrange interpolation at a fractional source-frame position.
// The ring holds the current packet and the neighboring frames across packets.
class CubicStereo {
    using Stereo = std::array<float, 2>;
    std::array<Stereo, 512> ring{};
    int64_t received = 0;
    double position = 0;
public:
    unsigned process(const float* input, unsigned count, float* out, unsigned capacity,
                     double step, bool tail) {
        for (unsigned i = 0; i < count; ++i, ++received)
            ring[received % ring.size()] = {input[2 * i], input[2 * i + 1]};
        unsigned n = 0;
        while (tail ? position < received : int64_t(position) + 2 < received) {
            if (n == capacity) throw std::runtime_error("cubic output full");
            auto center = int64_t(position);
            float f = float(position - center);
            auto sample = [&](int64_t index) -> Stereo {
                if (index < 0 || index >= received) return {};
                if (received - index > int64_t(ring.size())) throw std::runtime_error("cubic history lost");
                return ring[index % ring.size()];
            };
            auto a = sample(center - 1), b = sample(center), c = sample(center + 1), d = sample(center + 2);
            float wa = -f * (f - 1) * (f - 2) / 6, wb = (f + 1) * (f - 1) * (f - 2) / 2;
            float wc = -(f + 1) * f * (f - 2) / 2, wd = (f + 1) * f * (f - 1) / 6;
            for (unsigned ch = 0; ch < 2; ++ch)
                out[2 * n + ch] = wa * a[ch] + wb * b[ch] + wc * c[ch] + wd * d[ch];
            ++n;
            position += step;
        }
        return n;
    }
};
