#pragma once
#include <cstdint>
#include <array>
#include <stdexcept>
#include "audio_stream_format.hpp"
namespace audio_return {
struct Sample {int16_t left,right;uint8_t good;};
// IO provides ordered read/write and a bounded wait. Kernel transport never
// submits a fabric write when ACT1 busy or the selected PCM bank is owned.
template<class IO> class Writer {
 IO& io;uint64_t epoch=0,next=0;uint32_t sequence=0;bool active=false;
 void word64(unsigned a,uint64_t v){io.write(a,uint32_t(v));io.write(a+1,uint32_t(v>>32));}
 void command(uint32_t cmd){
  io.wait([&]{return !(io.read(1)&2);});uint32_t before=io.read(11);io.write(0,cmd);
  io.wait([&]{auto s=io.read(1);if(s&8)throw std::runtime_error("audio control fault");return !(s&2)&&io.read(11)!=before;});
 }
 public:
 explicit Writer(IO& x):io(x){if(io.read(0)!=0x41435431||io.read(16)!=0x50434d31)throw std::runtime_error("audio return identity");}
 // Validate the entire return format before any MMIO. Existing callers retain
 // the qualified analog PCM default and exactly the same register writes.
 void begin(uint64_t e,uint64_t first=0){begin(e,first,audio_stream::ReturnFormat{});}
 void begin(uint64_t e,uint64_t first,const audio_stream::ReturnFormat& format,bool audio_first=false){
  const auto capability=io.read(15);
  const auto tag=capability>>16;
  if((audio_first&&tag!=0x4153)||(!audio_first&&tag==0x4153))throw std::runtime_error("audio presentation mode mismatch");
  const auto physical_rate=(tag==0x4152||tag==0x4153) ? (capability&65535U) : 48000U;
  if(format.payload==audio_stream::Payload::iec61937_ac3||format.payload==audio_stream::Payload::iec61937_dts){
   if(!audio_stream::iec61937_return_supported(format))throw std::runtime_error("unsupported IEC 61937 return format");
   // Fail closed unless word 27 (0x414D) confirms exact Non-PCM rate mode is applied and idle:
   //   AC-3 (48 kHz Non-PCM): mode 3 -> req=3, applied=3, busy=0 -> 0x414D000F
   //   DTS  (44.1k Non-PCM):  mode 2 -> req=2, applied=2, busy=0 -> 0x414D000A
   const uint32_t expected_w27=(format.payload==audio_stream::Payload::iec61937_ac3)?0x414D000Fu:0x414D000Au;
   if((io.read(27)&0xFFFF001Fu)!=expected_w27)throw std::runtime_error("HDMI audio_mode Non-PCM not applied");
  } else if(!audio_stream::pcm_return_supported(format,physical_rate))throw std::runtime_error("unsupported audio return format");
  io.wait([&]{return !(io.read(1)&2);});word64(2,e);word64(4,first);command(audio_first?5:1);
  word64(18,e);word64(20,first);io.write(16,1);
  epoch=e;next=first;sequence=0;active=true;check();
 }
 void check(){if((io.read(1)&8)||(io.read(17)&8))throw std::runtime_error("audio return quarantined");}
 bool ready(){check();return !(io.read(17)&128);}
 void mute(bool m=true){command(m?3:4);}
 void map(uint64_t e,uint64_t rf,uint64_t field,uint64_t frame){
  if(!active||e!=epoch)throw std::runtime_error("audio map epoch");
  word64(2,e);word64(4,rf);word64(6,field);word64(8,frame);command(2);check();
 }
 void pcm(uint64_t e,uint64_t first,const Sample* samples,unsigned n){
  if(!active||e!=epoch||first!=next||!n||n>256||next>UINT64_MAX-n||sequence==UINT32_MAX)throw std::runtime_error("audio PCM sequence");
  for(unsigned k=0;k<n;k++)if(samples[k].good>3)throw std::runtime_error("audio validity");
  io.wait([&]{check();return !(io.read(17)&128);});
  io.packet(e,first,sequence,samples,n);
  io.write(16,4);check();next+=n;sequence++;
 }
 void stop(){if(active){io.write(16,2);active=false;}}
};
}
