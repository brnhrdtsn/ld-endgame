#include "efm_recovery_timeline.hpp"
#include <cassert>
#include <iostream>
static EfmPcmBlock block(int section,uint64_t generation=1,uint16_t epoch=0){
 EfmPcmBlock b{};b.generation=generation;b.epoch=epoch;b.section_time=section;
 b.section_rf=40000000+uint64_t(section)*1600000/3;
 b.section_fraction=0;b.section_rf_good=true;return b;
}
static EfmBoundary initial(){return {1,0,0,0,EFM_RESET,0};}
static EfmBoundary gap(uint64_t g=2,uint16_t e=1){return {g,50000000,0,e,EFM_BREAK,198};}
template<class F>void rejects(F f){bool failed=false;try{f();}catch(const std::runtime_error&){failed=true;}assert(failed);}
int main(){
 // During pause RF time advances while disc time stalls. Keep the same epoch,
 // reject the short repeated loop, then qualify a new moving RF/disc pair.
 {EfmRecoveryTimeline p;p.boundary(initial());assert(p.audio(block(50)));
  p.boundary({2,69000000,0,0,EFM_CLOCK_HOLD,0});
  for(int i=0;i<40;i++){auto b=block(50+(i%3),2);b.section_rf=70000000+i*1600000ULL/3;assert(!p.audio(b));}
  p.boundary(gap(3,1));
  for(int i=0;i<=8;i++){auto b=block(50+i,3,1);b.section_rf+=400000000;
   assert(p.audio(b)==(i==8));}
  assert(p.recovered==1);
 }
 // Only the explicitly identified metadata discontinuity is recoverable. The
 // physical RF epoch stays fixed and two qualified anchors must still agree.
 {EfmRecoveryTimeline p;p.boundary(initial());assert(p.audio(block(10)));
  p.boundary({2,50000000,0,0,EFM_METADATA_BREAK,0});
  auto bad=block(20,2);bad.section_rf_good=false;assert(!p.audio(bad));
  assert(!p.audio(block(9,2))); // cannot rebase to a backwards subcode clock
  assert(!p.audio(block(20,2)));assert(p.audio(block(21,2)));
  p.boundary({3,60000000,0,0,EFM_METADATA_BREAK,0});
  assert(!p.audio(block(30,3)));assert(p.audio(block(31,3)));
  assert(p.metadata_breaks==2&&p.recovered==2);
 }
 for(bool changed_epoch:{false,true}){
  EfmRecoveryTimeline p;p.boundary(initial());
  rejects([&]{p.boundary({2,0,uint32_t(changed_epoch?0:1),uint16_t(changed_epoch?1:0),EFM_METADATA_BREAK,0});});
 }
 {EfmRecoveryTimeline p;p.boundary(initial());assert(p.audio(block(10)));p.boundary(gap());
  auto bad=block(20,2,1);bad.section_rf_good=false;assert(!p.audio(bad));
  assert(!p.audio(block(21,2,1)));assert(p.audio(block(22,2,1)));
  assert(p.breaks==1&&p.recovered==1&&p.rejected==2);
  p.boundary(gap(3,2));p.boundary(gap(4,3));assert(!p.audio(block(40,4,3)));assert(p.audio(block(41,4,3)));
  assert(p.breaks==3&&p.recovered==2);
 }
 // Markers indicating transport loss/corruption are never treated as signal gaps.
 for(unsigned reason:{unsigned(EFM_FAULT),unsigned(EFM_OVERFLOW),unsigned(EFM_BAD_EVENT),unsigned(EFM_BREAK|EFM_LOSS),256U,512U}){
  EfmRecoveryTimeline p;p.boundary(initial());auto b=gap();b.reason=reason;rejects([&]{p.boundary(b);});
 }
 {EfmRecoveryTimeline p;p.boundary(initial());auto b=gap();b.lost_mod32=1;rejects([&]{p.boundary(b);});}
 {EfmRecoveryTimeline p;p.boundary(initial());rejects([&]{p.boundary(gap(3));});}
 {EfmRecoveryTimeline p;p.boundary(initial());p.audio(block(10));p.boundary(gap());
  rejects([&]{p.audio(block(11));}); // stale PCM cannot cross generations
  assert(!p.audio(block(9,2,1))); // backwards clock
  auto b=block(20,2,1);b.section_rf+=40000000;assert(!p.audio(b)); // false clock
  assert(!p.audio(block(20,2,1)));assert(!p.audio(block(22,2,1))); // require adjacent pair
  assert(p.audio(block(23,2,1)));
 }
 // No RF reference before a break: cannot claim alignment; remain muted.
 {EfmRecoveryTimeline p;p.boundary(initial());auto b=block(10);b.section_rf_good=false;assert(p.audio(b));p.boundary(gap());assert(!p.audio(block(20,2,1)));assert(!p.audio(block(21,2,1)));}
 // Break before any PCM is a fresh acquisition, not a stale timeline splice.
 {EfmRecoveryTimeline p;p.boundary(initial());p.boundary(gap());assert(!p.audio(block(20,2,1)));assert(p.audio(block(21,2,1)));}
 // Large RF values must not overflow intermediate rate checks.
 {EfmRecoveryTimeline p;p.boundary(initial());auto b=block(10);b.section_rf+=uint64_t(1)<<62;p.audio(b);p.boundary(gap());b=block(20,2,1);b.section_rf+=uint64_t(1)<<62;assert(!p.audio(b));b=block(21,2,1);b.section_rf+=uint64_t(1)<<62;assert(p.audio(b));}
 std::cout<<"PASS EFM recovery policy: signal breaks, repeated gaps, qualified reacquisition, stale/time rejection, fatal transport errors, large timestamps\n";
}
