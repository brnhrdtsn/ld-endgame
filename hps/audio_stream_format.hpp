// Shared software audio-route contract. Not a new on-wire ABI or codec implementation.
#pragma once
#include <cstdint>
namespace audio_stream {
enum class Source : uint32_t { analog=1, digital_pcm=2, dts=3, ac3=4 };
enum class Payload : uint32_t {
 analog_common=1, efm_records=2, pcm_s16_stereo=3,
 // Reserved / encoded HDMI contracts.
 ac3_rf_reserved=4, encoded_reserved=5, iec61937_ac3=6, iec61937_dts=7
};
struct ReturnFormat {
 uint32_t version=1;
 Source source=Source::analog;
 Payload payload=Payload::pcm_s16_stereo;
 uint32_t rate=48000, channels=2, bits=16;
};
constexpr bool known_source(Source s) {
 return s==Source::analog || s==Source::digital_pcm || s==Source::dts || s==Source::ac3;
}
constexpr bool input_matches(Source s, Payload p) {
 return (s==Source::analog && p==Payload::analog_common) ||
        ((s==Source::digital_pcm || s==Source::dts) && p==Payload::efm_records);
}
// Capability of the currently qualified combined board image, not a general
// claim that EFM recovery or the other decoders are absent from the repository.
constexpr bool current_board_input(Source s, Payload p) {
 return s==Source::analog && p==Payload::analog_common;
}
// This describes already DECODED, time-corrected PCM. Source is provenance;
// selecting DTS/AC-3 here does not decode it or enable encoded passthrough.
constexpr bool pcm_return_supported(const ReturnFormat& f,uint32_t physical_rate=48000) {
 return f.version==1 && known_source(f.source) &&
        f.payload==Payload::pcm_s16_stereo && f.rate==physical_rate &&
        (physical_rate==48000||physical_rate==44100) &&
        f.channels==2 && f.bits==16;
}
constexpr bool iec61937_return_supported(const ReturnFormat& f) {
 return f.version==1 && f.channels==2 && f.bits==16 &&
        ((f.source==Source::ac3 && f.payload==Payload::iec61937_ac3 && f.rate==48000) ||
         (f.source==Source::dts && f.payload==Payload::iec61937_dts && f.rate==44100));
}
}
