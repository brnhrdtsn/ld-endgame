// ASH1 analog+timing prototype wire contract. Not accepted by the installed ANA1 driver.
#pragma once
#include "analog_block.hpp"
#include "audio_timing_events.hpp"
#include "../host/efm_records.h"
namespace audio_timed {
template<bool EFM> struct Reader {
 static constexpr uint32_t magic=EFM?0x31485345:0x31485341,format=EFM?0x00010002:0x00010001;
 efm_reader efm{};
 uint64_t session=0,epoch=0,origin=0,sequence=0,index=0;bool active=false,failed=false,rf_ended=false,ended=false;
 audio_timing::Reader timing;
 bool begin(uint64_t s,uint64_t e,uint64_t o){
  if(active||!s||s<=session||(session&&e<=epoch))return false;
  if(!timing.begin(e))return false;efm_reader_init(&efm);session=s;epoch=e;origin=o;sequence=index=0;active=true;failed=rf_ended=ended=false;return true;
 }
 void quiesced(){active=false;}
 template<class Samples,class Event>bool accept(const unsigned char* p,size_t size,Samples samples,Event event){
  return accept(p,size,samples,event,[]{});
 }
 template<class Samples,class Event,class RfEnd>bool accept(const unsigned char* p,size_t size,Samples samples,Event event,RfEnd rf_end){
  if(!active||failed||ended)return false;auto fail=[&](){failed=true;timing.transport_fault();return false;};
  if(size!=16384)return fail();auto get=[&](size_t at,unsigned n){return analog_wire::get(p+at,int(n));};
  uint64_t flags=get(6,2),used=get(48,4),records=get(56,4),sample_count=get(60,4);
  if(get(0,4)!=magic||get(4,2)!=1||(flags&~3)||bool(flags&1)!=(sequence==0)||get(8,8)!=session||get(16,8)!=sequence||
   get(24,8)!=epoch||get(32,8)!=index||get(40,8)!=origin||get(52,4)!=format||sequence==UINT64_MAX||
   used<8||used>16320||(used&7)||!records)return fail();
  uint64_t next=index,count=0,total=0;bool rf=rf_ended,end=false;auto check=timing;auto efm_check=efm;
  for(size_t at=64;at<64+used;){
   uint64_t kind=get(at,2),reserved=get(at+2,2),bytes=get(at+4,4);size_t aligned=size_t((bytes+7)&~uint64_t(7));
   if(reserved||bytes>16312||8+aligned>64+used-at||end)return fail();const auto* data=p+at+8;
   if(kind==(EFM?5u:1u)){
    if constexpr(EFM){
     if(rf||!bytes||(bytes%16)||bytes/16>UINT64_MAX-next||efm_reader_feed(&efm_check,data,size_t(bytes),nullptr,nullptr))return fail();
     next+=bytes/16;total+=bytes/16;
    }else{
    if(rf||!bytes||(bytes&3)||bytes/4>UINT64_MAX-next)return fail();
    for(size_t k=0;k<bytes;k+=4){uint32_t w=uint32_t(analog_wire::get(data+k,4));int32_t v=analog_wire::signed_sample(w);if(w&0xfffe0000||v < -27153||v>27153)return fail();}
    next+=bytes/4;total+=bytes/4;
    try{(void)analog_wire::rf_position(origin,next-1);}catch(...){return fail();}
    }
   }else if(kind==2){audio_timing::Event v;if(bytes!=56||!check.accept(data,56,v))return fail();}
   else if(kind==3){if(bytes||rf)return fail();rf=true;}
   else if(kind==4){if(bytes||!rf)return fail();end=true;}
   else return fail();
   for(size_t k=size_t(bytes);k<aligned;k++)if(data[k])return fail();
   at+=8+aligned;count++;
  }
  if(count!=records||total!=sample_count||bool(flags&2)!=end)return fail();
  for(size_t at=64+size_t(used);at<size;at++)if(p[at])return fail();
  // Commit only after every subrecord and padding byte validates. Callback errors quarantine.
  auto deliver=timing;timing=check;efm=efm_check;index=next;sequence++;rf_ended=rf;ended=end;
  try{for(size_t at=64;at<64+used;){auto kind=get(at,2),bytes=get(at+4,4);const auto* data=p+at+8;
   if(kind==(EFM?5u:1u))samples(data,size_t(bytes/(EFM?16:4)));
   else if(kind==2){audio_timing::Event v;if(!deliver.accept(data,56,v))return fail();event(v);}
   else if(kind==3)rf_end();
   at+=8+size_t((bytes+7)&~uint64_t(7));
  }}catch(...){failed=true;timing.transport_fault();throw;}
  return true;
 }
};
}

namespace analog_timed {
constexpr uint32_t magic=0x31485341,format=0x00010001;
using Reader=audio_timed::Reader<false>;
}
namespace efm_timed {
constexpr uint32_t magic=0x31485345,format=0x00010002;
using Reader=audio_timed::Reader<true>;
}
