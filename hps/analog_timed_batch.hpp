// Decode once per ownership block; preserve timing-event order. Bounded lookahead
// is at most 4080 common samples (<25 PCM frames), inside the 256-frame source ring.
#pragma once
#include "analog_timed_block.hpp"
#include <cstring>
namespace analog_timed {
template<class Samples,class Event>
bool accept_batched(Reader& reader,const unsigned char* data,size_t size,Samples audio,Event timing){
 std::array<unsigned char,16320> samples{};
 std::array<audio_timing::Event,255> events{};
 size_t count=0,ne=0;
 if(!reader.accept(data,size,[&](const unsigned char*p,size_t n){
   if(n>(samples.size()/4-count))throw std::runtime_error("batch samples");
   std::memcpy(samples.data()+count*4,p,n*4);count+=n;
  },[&](const audio_timing::Event&e){
   if(ne==events.size())throw std::runtime_error("batch events");events[ne++]=e;
  }))return false;
 try{if(count)audio(samples.data(),count);for(size_t i=0;i<ne;i++)timing(events[i]);}
 catch(...){reader.failed=true;reader.timing.transport_fault();throw;}
 return true;
}
}
