#pragma once
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <deque>
#include <mutex>
#include <vector>

// Map physical I2S frame numbers back to fractional decoder sample positions.
// Only the output thread publishes segments. It never holds this lock during I/O.
class PcmRateHistory {
    struct Segment { uint64_t first; double source, step; };
    mutable std::mutex mutex;
    std::deque<Segment> segments{{0, 0, 903168.0 / 903125.0}};
public:
    void append(uint64_t first, double source, double step) {
        std::lock_guard lock(mutex);
        if (step == segments.back().step) return;
        if (first == segments.back().first) segments.pop_back();
        segments.push_back({first, source, step});
        while (segments.size() > 1 && segments[1].first + 2 * 44100 < first)
            segments.pop_front();
    }
    double source_at(double frame) const {
        std::lock_guard lock(mutex);
        for (auto it = segments.rbegin(); it != segments.rend(); ++it)
            if (frame >= it->first) return it->source + (frame - it->first) * it->step;
        return NAN;
    }
};

class DisplaySyncServo {
    struct Anchor { double rf; int32_t section; };
    struct Display { uint64_t cycle, rf; double physical; unsigned parity; };
    struct Observation { uint64_t cycle; double error_ms; };
    std::deque<Anchor> anchors;
    std::deque<Display> pictures;
    std::deque<Observation> evidence;
    uint64_t last_rf = 0, last_command = 0;
    static constexpr uint64_t mhz = 80000000;
public:
    // Cap trim at +/-500 ppm (<0.9 cents): keeps SRC_SINC_BEST_QUALITY within
    // DE25 Cortex-A76 cache (~23% isolated / ~32% live CPU vs 99% at -2500 ppm).
    static constexpr int max_ppm = 500;
    std::atomic<int> ppm{0};
    unsigned observations = 0;
    void reset() {
        anchors.clear();
        pictures.clear();
        evidence.clear();
        last_rf = last_command = 0;
        ppm.store(0);
    }
    void anchor(double rf, int32_t section) {
        if (!anchors.empty() && rf <= anchors.back().rf) reset();
        anchors.push_back({rf, section});
        if (anchors.size() > 100) anchors.pop_front();
    }
    void display(uint64_t cycles, uint64_t rf, double physical, unsigned parity) {
        if (rf && rf != last_rf) pictures.push_back({cycles, rf, physical, parity});
        last_rf = rf;
    }
    void update(uint64_t now, int32_t base, int64_t origin, const PcmRateHistory& history) {
        while (!pictures.empty()) {
            auto p = pictures.front();
            if (now - p.cycle <= mhz / 4 && (anchors.empty() || anchors.back().rf <= p.rf)) break;
            pictures.pop_front();
            if (now - p.cycle > mhz / 4) continue;
            auto b = std::upper_bound(anchors.begin(), anchors.end(), double(p.rf),
                                      [](double x, const Anchor& a) { return x < a.rf; });
            if (b == anchors.begin() || b == anchors.end()) continue;
            auto a = std::prev(b);
            double span = b->rf - a->rf;
            if (a->section + 1 != b->section || span < 522666 || span > 544000) continue;
            double media = (double(a->section) - base + (p.rf - a->rf) / span) * 588 + 726 + p.parity;
            double error = (history.source_at(p.physical) - origin - media) / 44.1;
            if (std::isfinite(error)) {
                evidence.push_back({p.cycle, error});
                ++observations;
            }
        }
        if (now - last_command < mhz / 25) return;
        last_command = now;
        while (!evidence.empty() && now - evidence.front().cycle > mhz * 8 / 10) evidence.pop_front();
        if (evidence.size() < 4 || now - evidence.back().cycle > mhz / 4 ||
            evidence.back().cycle - evidence.front().cycle < mhz * 4 / 10) {
            ppm.store(0);
            return;
        }
        std::vector<double> values;
        for (auto& e : evidence) values.push_back(e.error_ms);
        std::sort(values.begin(), values.end());
        double median = (values[values.size() / 2] + values[(values.size() - 1) / 2]) / 2;
        double outside = std::copysign(std::max(0., std::abs(median) - 2), median);
        ppm.store(std::clamp(int(std::lround(outside * 400)), -max_ppm, max_ppm));
    }
};
