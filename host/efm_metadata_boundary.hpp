// Audio-only discontinuity: the current metadata cannot be repaired reliably.
#pragma once
#include <stdexcept>
struct EfmMetadataBoundary : std::runtime_error {
 const bool held_clock;
 explicit EfmMetadataBoundary(bool held=false):std::runtime_error(held ?
     "EFM audio metadata discontinuity: repeated disc time" :
     "EFM audio metadata discontinuity: cross-track repair"),held_clock(held){}
};
