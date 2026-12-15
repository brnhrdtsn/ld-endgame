// Signal-break recovery on the original PCM clock; never use consumed RF as PCM time.
#pragma once
#include "efm_incremental.h"
#include <stdexcept>
class EfmRecoveryTimeline {
 using Wide=__int128;
 bool initialized=false,have_anchor=false,have_candidate=false,reacquiring=false,had_audio=false;
 bool held_clock=false;
 uint64_t generation=0; uint16_t epoch=0;
 EfmPcmBlock anchor{},candidate{};
 static bool consistent(const EfmPcmBlock&a,const EfmPcmBlock&b){
  const Wide ds=Wide(b.section_time)-a.section_time;
  const Wide dr=Wide(b.section_rf)*4+b.section_fraction-Wide(a.section_rf)*4-a.section_fraction;
  return ds>0 && dr>0 && dr*75*100>=ds*160000000*98 && dr*75*100<=ds*160000000*102;
 }
 public:
 uint64_t breaks=0,metadata_breaks=0,recovered=0,rejected=0;
 void boundary(const EfmBoundary&b){
  if(!initialized){
   if(b.generation!=1||b.reason!=EFM_RESET||b.lost_mod32)throw std::runtime_error("invalid initial EFM boundary");
   initialized=true;
  }else{
   const bool metadata=b.reason==EFM_METADATA_BREAK||b.reason==EFM_CLOCK_HOLD;
   if(b.generation!=generation+1||(b.reason!=EFM_BREAK&&!metadata)||b.lost_mod32||
      (metadata&&b.epoch!=epoch))
    throw std::runtime_error("non-signal EFM boundary");
   ++breaks;if(metadata)++metadata_breaks;
   if(b.reason==EFM_CLOCK_HOLD){held_clock=true;have_anchor=false;}
   reacquiring=true;have_candidate=false;
  }
  generation=b.generation;epoch=b.epoch;
 }
 bool audio(const EfmPcmBlock&b){
  if(!initialized||b.generation!=generation||b.epoch!=epoch||b.section_time<0||b.section_fraction>3)
   throw std::runtime_error("EFM recovery identity/time");
  if(reacquiring){
   if(!b.section_rf_good||(had_audio&&!have_anchor&&!held_clock)){++rejected;return false;}
   // A changed/invalid subcode clock stays silent. No extrapolation across a seek.
   if(have_anchor&&!consistent(anchor,b)){have_candidate=false;++rejected;return false;}
   if(held_clock && have_candidate && consistent(candidate,b)){
    // Require clock progression beyond a short repeating still-frame loop.
    if(int64_t(b.section_time)-candidate.section_time<8){++rejected;return false;}
   }else if(!have_candidate||b.section_time!=candidate.section_time+1||!consistent(candidate,b)){
    candidate=b;have_candidate=true;++rejected;return false;
   }
   held_clock=false;reacquiring=false;++recovered;
  }
  had_audio=true;
  if(b.section_rf_good){anchor=b;have_anchor=true;}
  return true;
 }
};
