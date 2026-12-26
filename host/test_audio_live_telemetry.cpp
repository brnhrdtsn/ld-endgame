// Self-checking UBSan unit tests for hps/audio_live_telemetry.hpp
#include "audio_live_telemetry.hpp"
#include <cassert>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <iostream>
#include <string>
#include <thread>
#include <unistd.h>

int main() {
    using namespace audio_live;

    // 1. Channel router: Stereo -> Left -> Right click-free crossfade
    {
        StereoChannelRouter router(ChannelMode::Stereo);
        float l = 0.8f, r = -0.4f;
        bool lg = true, rg = true;
        router.process(l, r, lg, rg);
        assert(std::fabs(l - 0.8f) < 1e-4f && std::fabs(r + 0.4f) < 1e-4f);

        router.set_mode(ChannelMode::Left);
        for (int i = 0; i < 600; ++i) {
            l = 0.8f; r = -0.4f; lg = true; rg = false;
            router.process(l, r, lg, rg);
        }
        assert(std::fabs(l - 0.8f) < 1e-4f && std::fabs(r - 0.8f) < 1e-4f && lg && rg);

        router.set_mode(ChannelMode::Right);
        for (int i = 0; i < 600; ++i) {
            l = 0.8f; r = -0.4f; lg = false; rg = true;
            router.process(l, r, lg, rg);
        }
        assert(std::fabs(l + 0.4f) < 1e-4f && std::fabs(r + 0.4f) < 1e-4f && lg && rg);
    }

    // 2. StereoDelayLine: exact sample delay at -40 ms (0 samples), 0 ms (40 ms), +50 ms (90 ms)
    {
        StereoDelayLine dl(48000, -40, 40);
        assert(dl.delay_samples() == 0);
        auto out0 = dl.process({1234, -5678, 3});
        assert(out0.left == 1234 && out0.right == -5678 && out0.good == 3);

        StereoDelayLine dl2(48000, 0, 40);
        assert(dl2.delay_samples() == 1920);
        for (int i = 0; i < 1920; ++i) {
            auto s = dl2.process({int16_t(i + 1), int16_t(-(i + 1)), 3});
            assert(s.left == 0 && s.right == 0);
        }
        auto s1920 = dl2.process({9999, -9999, 3});
        assert(s1920.left == 1 && s1920.right == -1 && s1920.good == 3);

        // Live change +50 ms -> 90 ms (4320 samples), smooth crossfade, zero crashes
        dl2.set_delay_ms(50);
        assert(dl2.delay_samples() == 4320);
        for (int i = 0; i < 600; ++i) {
            (void)dl2.process({1000, -1000, 3});
        }
    }

    // 3. LiveControl + TelemetryPublisher file round-trip
    {
        const std::string ctrl_path = "/tmp/test_audio_ctrl_" + std::to_string(getpid()) + ".txt";
        const std::string tel_path  = "/tmp/test_audio_tel_"  + std::to_string(getpid()) + ".json";
        {
            std::ofstream f(ctrl_path);
            f << "analog_channel=left\nlip_sync_ms=35\n";
        }
        setenv("ENDGAME_AUDIO_CTRL", ctrl_path.c_str(), 1);
        setenv("ENDGAME_AUDIO_TELEMETRY", tel_path.c_str(), 1);

        LiveControl ctrl;
        assert(ctrl.analog_channel == ChannelMode::Left);
        assert(ctrl.lip_sync_ms == 35);

        TelemetryPublisher pub;
        assert(pub.enabled());
        for (int i = 0; i < 480; ++i) {
            pub.observe_pcm(16384, -8192); // -6 dBFS L, -12 dBFS R
        }
        TelemetryPublisher::Snapshot snap;
        snap.source = "analog";
        snap.mode = "pcm";
        snap.rate = 44100;
        snap.analog_channel = channel_mode_name(ctrl.analog_channel);
        snap.lip_sync_ms = ctrl.lip_sync_ms;
        snap.cx_enabled = true;
        snap.cx_gain_db = -7.5;
        snap.codec = "Analog FM Left";
        snap.locked = true;
        snap.frames_ok = 480;
        pub.maybe_publish(snap, true);

        std::ifstream tf(tel_path);
        std::string json((std::istreambuf_iterator<char>(tf)), std::istreambuf_iterator<char>());
        assert(json.find("\"analog_channel\":\"left\"") != std::string::npos);
        assert(json.find("\"lip_sync_ms\":35") != std::string::npos);
        assert(json.find("\"cx_enabled\":true") != std::string::npos);
        assert(json.find("\"peak_l_dbfs\":-6.0") != std::string::npos);
        assert(json.find("\"peak_r_dbfs\":-12.0") != std::string::npos);

        // 4. Concurrent multi-threaded observe_pcm() + maybe_publish() stress (C-4 regression)
        std::thread writer([&]() {
            for (int i = 0; i < 20000; ++i) {
                pub.observe_pcm(int16_t((i % 16000) + 100), int16_t(-((i % 12000) + 100)));
            }
        });
        std::thread publisher([&]() {
            for (int i = 0; i < 80; ++i) {
                TelemetryPublisher::Snapshot s = snap;
                s.frames_ok = uint64_t(480 + i);
                pub.maybe_publish(s, true);
            }
        });
        writer.join();
        publisher.join();

        std::remove(ctrl_path.c_str());
        std::remove(tel_path.c_str());
    }

    std::cout << "PASS test_audio_live_telemetry\n";
    return 0;
}
