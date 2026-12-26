#pragma once
#include "../hps/audio_timing_events.hpp"
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <stdexcept>
#include <string>

// One atomic observation per second, tagged with its hardware session.
// Count qualified input fields, so the HDMI logo cannot qualify as a disc.
class AdcTrackEvidence {
    using Clock = std::chrono::steady_clock;
    const char* path = std::getenv("ENDGAME_ADC_EVIDENCE");
    uint64_t session, fields = 0, sequence = 0;
    Clock::time_point next = Clock::now() + std::chrono::seconds(1);
public:
    static constexpr uint32_t kFlagDtsDetected = 1u << 0;
    static constexpr uint32_t kFlagAc3Locked   = 1u << 1;
    static constexpr uint32_t kFlagAc3Absent   = 1u << 2;
    static constexpr uint32_t kFlagEfmAbsent   = 1u << 3;

    explicit AdcTrackEvidence(uint64_t session) : session(session) {}
    uint64_t field_count() const { return fields; }
    void timing(const audio_timing::Event& e) {
        if (!e.startup() && (e.flags & 0x22) == 0x22) ++fields;
    }
    void update(uint64_t qualified_sections = 0, uint32_t flags = 0, bool force = false) {
        if (!path) return;
        auto now = Clock::now();
        if (!force && now < next) return;
        next = now + std::chrono::seconds(1);
        std::string temporary = std::string(path) + ".tmp";
        std::ofstream out(temporary);
        out << session << ' ' << ++sequence << ' ' << fields << ' ' << qualified_sections << ' ' << flags << '\n';
        out.close();
        if (!out || std::rename(temporary.c_str(),path))
            throw std::runtime_error("publish ADC track evidence");
    }
};
