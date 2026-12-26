// Shared live audio controls (analog dual-mono routing, click-free lip-sync delay)
// and 5 Hz atomic JSON telemetry (stereo VU/peak, CX14 gain reduction, codec health)
// for analog-adc, digital-adc, ac3-adc, and dts-adc.
#pragma once

#include "audio_return_writer.hpp"
#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <mutex>
#include <string>
#include <string_view>
#include <sys/stat.h>

namespace audio_live {

enum class ChannelMode : uint8_t { Stereo = 0, Left = 1, Right = 2 };

inline const char* channel_mode_name(ChannelMode m) {
    switch (m) {
        case ChannelMode::Left:  return "left";
        case ChannelMode::Right: return "right";
        default:                 return "stereo";
    }
}

inline ChannelMode parse_channel_mode(std::string_view s) {
    if (s == "left")  return ChannelMode::Left;
    if (s == "right") return ChannelMode::Right;
    return ChannelMode::Stereo;
}

// Polls a small atomic key=value control file (ENDGAME_AUDIO_CTRL) at ~5 Hz via stat() mtime.
// Format (one per line):
//   analog_channel=stereo|left|right
//   lip_sync_ms=-40..150
class LiveControl {
    using Clock = std::chrono::steady_clock;
    std::string path_;
    Clock::time_point next_poll_{};
    time_t last_mtime_ = 0;
    long last_nsec_ = -1;
    int min_ms_ = -40;
    int max_ms_ = 150;

    void parse_file() {
        std::ifstream f(path_);
        if (!f) return;
        std::string line;
        while (std::getline(f, line)) {
            auto eq = line.find('=');
            if (eq == std::string::npos) continue;
            std::string key = line.substr(0, eq);
            std::string val = line.substr(eq + 1);
            while (!val.empty() && (val.back() == '\r' || val.back() == '\n' || val.back() == ' '))
                val.pop_back();
            if (key == "analog_channel") {
                analog_channel = parse_channel_mode(val);
            } else if (key == "lip_sync_ms") {
                try {
                    int ms = std::stoi(val);
                    lip_sync_ms = std::clamp(ms, min_ms_, max_ms_);
                } catch (...) {}
            }
        }
    }

public:
    ChannelMode analog_channel = ChannelMode::Stereo;
    int lip_sync_ms = 0;

    explicit LiveControl(int min_ms = -40, int max_ms = 150)
        : min_ms_(min_ms), max_ms_(max_ms) {
        if (const char* env_ch = std::getenv("ENDGAME_ANALOG_CHANNEL"); env_ch && *env_ch) {
            analog_channel = parse_channel_mode(env_ch);
        }
        if (const char* env_ls = std::getenv("ENDGAME_LIP_SYNC_MS"); env_ls && *env_ls) {
            try {
                lip_sync_ms = std::clamp(std::stoi(env_ls), min_ms_, max_ms_);
            } catch (...) {}
        }
        if (const char* p = std::getenv("ENDGAME_AUDIO_CTRL"); p && *p) {
            path_ = p;
            poll(true);
        }
    }

    // Returns true if either setting changed since the previous poll.
    bool poll(bool force = false) {
        if (path_.empty()) return false;
        auto now = Clock::now();
        if (!force && now < next_poll_) return false;
        next_poll_ = now + std::chrono::milliseconds(200);
        struct stat st{};
        if (stat(path_.c_str(), &st) != 0) return false;
#if defined(__APPLE__)
        long nsec = st.st_mtimespec.tv_nsec;
#else
        long nsec = st.st_mtim.tv_nsec;
#endif
        if (!force && st.st_mtime == last_mtime_ && nsec == last_nsec_) return false;
        last_mtime_ = st.st_mtime;
        last_nsec_ = nsec;
        auto prev_ch = analog_channel;
        int prev_ms = lip_sync_ms;
        parse_file();
        return (analog_channel != prev_ch) || (lip_sync_ms != prev_ms);
    }
};

// Click-free 10 ms stereo/left/right channel router (for Analog FM stereo / dual-mono / commentary).
class StereoChannelRouter {
    static constexpr float kStep = 1.0f / 480.0f; // 10 ms @ 48 kHz
    float g_ll_ = 1.0f, g_lr_ = 0.0f;
    float g_rl_ = 0.0f, g_rr_ = 1.0f;
    ChannelMode mode_ = ChannelMode::Stereo;

    static void approach(float& cur, float target) {
        if (cur < target) cur = std::min(target, cur + kStep);
        else if (cur > target) cur = std::max(target, cur - kStep);
    }

public:
    explicit StereoChannelRouter(ChannelMode init = ChannelMode::Stereo) : mode_(init) {
        g_ll_ = (init != ChannelMode::Right) ? 1.0f : 0.0f;
        g_lr_ = (init == ChannelMode::Right) ? 1.0f : 0.0f;
        g_rl_ = (init == ChannelMode::Left)  ? 1.0f : 0.0f;
        g_rr_ = (init != ChannelMode::Left)  ? 1.0f : 0.0f;
    }

    void set_mode(ChannelMode m) { mode_ = m; }
    ChannelMode mode() const { return mode_; }

    void process(float& l, float& r, bool& l_good, bool& r_good) {
        const float t_ll = (mode_ != ChannelMode::Right) ? 1.0f : 0.0f;
        const float t_lr = (mode_ == ChannelMode::Right) ? 1.0f : 0.0f;
        const float t_rl = (mode_ == ChannelMode::Left)  ? 1.0f : 0.0f;
        const float t_rr = (mode_ != ChannelMode::Left)  ? 1.0f : 0.0f;
        approach(g_ll_, t_ll);
        approach(g_lr_, t_lr);
        approach(g_rl_, t_rl);
        approach(g_rr_, t_rr);
        const float in_l = l_good ? l : 0.0f;
        const float in_r = r_good ? r : 0.0f;
        l = g_ll_ * in_l + g_lr_ * in_r;
        r = g_rl_ * in_l + g_rr_ * in_r;
        if (mode_ == ChannelMode::Left)  r_good = l_good;
        else if (mode_ == ChannelMode::Right) l_good = r_good;
    }
};

// Click-free stereo PCM lip-sync delay ring (-40..+150 ms relative to nominal 40 ms baseline).
class StereoDelayLine {
    static constexpr size_t kCap = 16384; // power of 2 (~371 ms @ 44.1k, ~341 ms @ 48k)
    static constexpr size_t kMask = kCap - 1;
    std::array<audio_return::Sample, kCap> ring_{};
    size_t wp_ = 0;
    uint32_t rate_ = 44100;
    size_t nominal_ = 1764;
    size_t cur_delay_ = 1764;
    size_t prev_delay_ = 1764;
    unsigned xfade_rem_ = 0;
    unsigned xfade_len_ = 441; // 10 ms linear crossfade

    size_t ms_to_delay(int ms) const {
        const long delta = std::lround(double(ms) * double(rate_) / 1000.0);
        const long total = long(nominal_) + delta;
        const long clamped = std::clamp<long>(total, 0L, long(kCap - 64));
        return size_t(clamped);
    }

    static int16_t blend16(int16_t a, int16_t b, float alpha) {
        long q = std::lround(double(a) * (1.0 - double(alpha)) + double(b) * double(alpha));
        return int16_t(std::clamp(q, -32768L, 32767L));
    }

public:
    explicit StereoDelayLine(uint32_t sample_rate = 44100, int init_ms = 0, unsigned nominal_ms = 40)
        : rate_(sample_rate),
          nominal_(size_t(std::lround(double(nominal_ms) * double(sample_rate) / 1000.0))),
          xfade_len_(std::max<unsigned>(64, sample_rate / 100)) {
        cur_delay_ = prev_delay_ = ms_to_delay(init_ms);
    }

    void set_delay_ms(int ms) {
        const size_t target = ms_to_delay(ms);
        if (target == cur_delay_) return;
        prev_delay_ = cur_delay_;
        cur_delay_ = target;
        xfade_rem_ = xfade_len_;
    }

    size_t delay_samples() const { return cur_delay_; }

    audio_return::Sample process(audio_return::Sample in) {
        ring_[wp_] = in;
        const auto cur_s = ring_[(wp_ - cur_delay_) & kMask];
        wp_ = (wp_ + 1) & kMask;
        if (xfade_rem_ == 0) return cur_s;
        const auto old_s = ring_[((wp_ - 1) - prev_delay_) & kMask];
        const float alpha = 1.0f - (float(xfade_rem_) / float(xfade_len_));
        --xfade_rem_;
        return {
            blend16(old_s.left, cur_s.left, alpha),
            blend16(old_s.right, cur_s.right, alpha),
            uint8_t(old_s.good & cur_s.good)
        };
    }
};

// Lightweight 5 Hz atomic JSON audio telemetry publisher for Web UI VU & Health meters.
class TelemetryPublisher {
    using Clock = std::chrono::steady_clock;
    std::string path_;
    Clock::time_point next_pub_{};
    mutable std::mutex mtx_;
    int peak_l_ = 0, peak_r_ = 0;
    double sum_sq_l_ = 0.0, sum_sq_r_ = 0.0;
    uint64_t n_samples_ = 0;

    static double to_dbfs(double lin) {
        if (lin <= 1e-6) return -96.0;
        const double db = 20.0 * std::log10(lin);
        return std::clamp(db, -96.0, 0.0);
    }

public:
    struct Snapshot {
        const char* source = "analog";
        const char* mode = "pcm";
        uint32_t rate = 44100;
        const char* analog_channel = "stereo";
        int lip_sync_ms = 0;
        bool cx_enabled = false;
        double cx_gain_db = 0.0;
        std::string codec;
        bool locked = true;
        uint64_t frames_ok = 0;
        uint64_t errors = 0;
        uint64_t extra_errors = 0;
        const char* extra_label = "";
    };

    TelemetryPublisher() {
        if (const char* p = std::getenv("ENDGAME_AUDIO_TELEMETRY"); p && *p) {
            path_ = p;
        }
    }

    bool enabled() const { return !path_.empty(); }

    void observe_pcm(int16_t l, int16_t r) {
        const int al = std::abs(int(l));
        const int ar = std::abs(int(r));
        const double dl = double(l) / 32768.0;
        const double dr = double(r) / 32768.0;
        const double sq_l = dl * dl;
        const double sq_r = dr * dr;
        std::lock_guard<std::mutex> lk(mtx_);
        if (al > peak_l_) peak_l_ = al;
        if (ar > peak_r_) peak_r_ = ar;
        sum_sq_l_ += sq_l;
        sum_sq_r_ += sq_r;
        ++n_samples_;
    }

    void maybe_publish(const Snapshot& s, bool force = false) {
        if (path_.empty()) return;
        const auto now = Clock::now();
        if (!force && now < next_pub_) return;
        next_pub_ = now + std::chrono::milliseconds(200);

        int snap_pk_l = 0, snap_pk_r = 0;
        double snap_sq_l = 0.0, snap_sq_r = 0.0;
        uint64_t snap_n = 0;
        {
            std::lock_guard<std::mutex> lk(mtx_);
            snap_pk_l = peak_l_;
            snap_pk_r = peak_r_;
            snap_sq_l = sum_sq_l_;
            snap_sq_r = sum_sq_r_;
            snap_n = n_samples_;
            peak_l_ = peak_r_ = 0;
            sum_sq_l_ = sum_sq_r_ = 0.0;
            n_samples_ = 0;
        }

        const double peak_l_db = (snap_n > 0) ? to_dbfs(double(snap_pk_l) / 32768.0) : -96.0;
        const double peak_r_db = (snap_n > 0) ? to_dbfs(double(snap_pk_r) / 32768.0) : -96.0;
        const double rms_l_db  = (snap_n > 0) ? to_dbfs(std::sqrt(snap_sq_l / double(snap_n))) : -96.0;
        const double rms_r_db  = (snap_n > 0) ? to_dbfs(std::sqrt(snap_sq_r / double(snap_n))) : -96.0;
        const bool has_meters = (snap_n > 0);

        const double wall_s = std::chrono::duration<double>(
            std::chrono::system_clock::now().time_since_epoch()).count();
        char buf[640];
        const int len = std::snprintf(
            buf, sizeof(buf),
            "{\"ts\":%.3f,\"source\":\"%s\",\"mode\":\"%s\",\"rate\":%u,"
            "\"has_meters\":%s,\"peak_l_dbfs\":%.1f,\"peak_r_dbfs\":%.1f,"
            "\"rms_l_dbfs\":%.1f,\"rms_r_dbfs\":%.1f,"
            "\"analog_channel\":\"%s\",\"lip_sync_ms\":%d,"
            "\"cx_enabled\":%s,\"cx_gain_db\":%.1f,"
            "\"codec\":\"%s\",\"locked\":%s,"
            "\"frames_ok\":%llu,\"errors\":%llu,\"extra_errors\":%llu,\"extra_label\":\"%s\"}\n",
            wall_s, s.source, s.mode, s.rate,
            has_meters ? "true" : "false", peak_l_db, peak_r_db, rms_l_db, rms_r_db,
            s.analog_channel, s.lip_sync_ms,
            s.cx_enabled ? "true" : "false", s.cx_gain_db,
            s.codec.c_str(), s.locked ? "true" : "false",
            static_cast<unsigned long long>(s.frames_ok),
            static_cast<unsigned long long>(s.errors),
            static_cast<unsigned long long>(s.extra_errors),
            s.extra_label);
        if (len <= 0 || size_t(len) >= sizeof(buf)) return;
        std::string tmp = path_ + ".tmp";
        std::ofstream out(tmp, std::ios::trunc);
        if (!out) return;
        out.write(buf, len);
        out.close();
        if (out) std::rename(tmp.c_str(), path_.c_str());
    }
};

} // namespace audio_live
