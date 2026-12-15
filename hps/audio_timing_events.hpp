// Version1 seven little-endian u64 words; transport fault is an additional mandatory sideband.
#pragma once
#include <array>
#include <cstddef>
#include <cstdint>
namespace audio_timing {
// Type0x80: edge_rf=submit cycles, field_rf=delivery-observation cycles,
// display_rf=PCM frame; flags16=matched,17=muted. No video payload in this type.
struct Event {uint64_t epoch,sequence,cycles,flags,edge_rf,field_rf,display_rf;
 bool startup()const{return (flags&0x80)!=0;}
};
class Reader {
 uint64_t epoch_=0,next_=0,last_cycle_=0;bool active_=false,ever_=false,fault_=false,stamp_=false;
 public:
 bool begin(uint64_t epoch){if(ever_&&epoch<=epoch_){fault_=true;return false;}epoch_=epoch;next_=last_cycle_=0;stamp_=false;ever_=active_=true;fault_=false;return true;}
 void transport_fault(){fault_=true;}
 bool fault()const{return fault_;}
 bool accept(const unsigned char* p,size_t bytes,Event& output){
  if(!active_||fault_)return false;
  auto fail=[&](){fault_=true;return false;};
  if(bytes!=56)return fail();
  std::array<uint64_t,7> w{};
  for(size_t i=0;i<7;i++)for(size_t j=0;j<8;j++)w[i]|=uint64_t(p[i*8+j])<<(j*8);
  uint64_t f=w[3];
  bool stamp=(f&0x80)!=0;
  bool malformed=stamp ? ((f&~uint64_t(0x30080))||stamp_||w[4]>w[5]||w[5]>w[2]) :
    ((f&~uint64_t(0xff7f))||!(f&7)||(!(f&1)&&((f&0xff18)||w[4]))||
    (!(f&2)&&((f&32)||w[5]))||(!(f&4)&&((f&64)||w[6])));
  if(w[0]!=epoch_||w[1]!=next_||next_==UINT64_MAX||w[2]==UINT64_MAX||(next_&&w[2]<=last_cycle_)||
    malformed)return fail();
  output={w[0],w[1],w[2],f,w[4],w[5],w[6]};next_++;last_cycle_=w[2];stamp_|=stamp;return true;
 }
};
}
