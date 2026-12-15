// SPDX-License-Identifier: GPL-3.0-or-later
// Links the pinned ld-decode-tools reference stages; experimental PCM only.
#pragma once
#include <cstdint>
#include <cstddef>
#include <memory>
#include "efm_records.h"
struct EfmPcmBlock {
    uint64_t generation, source_watermark; // consumed RF endpoint, NOT PCM time
    uint16_t epoch;
    uint8_t fraction;
    int32_t section_time; // recovered EFM subcode time, not calibrated RF alignment
    // Qualified input SECTION boundary, not yet calibrated PCM sample time.
    uint64_t section_rf=0; uint8_t section_fraction=0; bool section_rf_good=false;
    int16_t samples[1176]; // 588 interleaved stereo frames at 44.1 kHz
    uint8_t quality[1176]; // bit0 invalid, bit1 concealed
};
// A specifically identified metadata repair failure, not transport loss or a
// generic decoder bound. Consumers may discard/reacquire audio in the same RF epoch.
constexpr unsigned EFM_METADATA_BREAK=1024;
constexpr unsigned EFM_CLOCK_HOLD=2048;
struct EfmBoundary {
    uint64_t generation, source;
    uint32_t lost_mod32;
    uint16_t epoch;
    unsigned reason; // transport flags; 256 bounds; 512 malformed; 1024 metadata
    unsigned discarded_pending_events;
};
class EfmIncremental {
public:
    using PcmSink = void (*)(void *, const EfmPcmBlock &);
    using BoundarySink = void (*)(void *, const EfmBoundary &);
    EfmIncremental(PcmSink, BoundarySink, void *);
    // Optional consecutive-event acquisition holdoff after signal BREAK only.
    EfmIncremental(PcmSink, BoundarySink, void *, unsigned stable_events);
    ~EfmIncremental();
    EfmIncremental(const EfmIncremental &) = delete;
    EfmIncremental &operator=(const EfmIncremental &) = delete;
    bool feed(const uint8_t *, size_t);
    // Finite-file endpoint only. Default discards pending lookahead; no synthesis.
    // reference_flush=true reproduces the offline reference's terminal policy.
    bool finish(bool reference_flush=false);
private:
    struct Impl;
    std::unique_ptr<Impl> p;
};
