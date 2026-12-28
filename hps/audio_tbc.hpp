// Bounded arithmetic kernels only. Caller owns qualified anchors, epochs and storage.
#pragma once
#include <array>
#include <cstdint>
#include <cstddef>
#include <algorithm>
namespace audio_tbc {
using wide=__int128;
struct Anchor {uint64_t tick,rf,epoch;uint8_t phase;bool good;};
struct Position {uint64_t integer=0;uint32_t fraction=0;bool good=false,estimated=false;};
inline Position map(uint64_t origin,uint64_t epoch,uint64_t frame,const Anchor& a,const Anchor& b,
                    bool field_good=false,uint64_t field_rf=0,uint64_t field_epoch=0,uint32_t output_rate=48000,
                    uint32_t line_ticks=1716){
 if((output_rate!=48000&&output_rate!=44100)||(line_ticks!=1716&&line_ticks!=1728))return {};
 const wide tick_num=output_rate==44100?30000:1125,tick_den=output_rate==44100?49:2;
 const wide dt=wide(b.tick)-a.tick,ar=wide(a.rf)*256+a.phase,br=wide(b.rf)*256+b.phase;
 const wide dr=br-ar,off=wide(frame)*tick_num-wide(a.tick)*tick_den;
 const wide dt_min=wide(line_ticks)*(line_ticks==1728?8:9),dt_max=wide(line_ticks)*13;
 const wide after_min_lines=line_ticks==1728?7:8;
 if(!a.good||!b.good||a.epoch!=epoch||b.epoch!=epoch||dt<=0||dt>dt_max||dr<=0||
    off<0||off>=tick_den*dt||a.rf<origin||a.rf-origin>=(uint64_t(1)<<48))return {};
 const bool bridge=field_good&&field_epoch==epoch&&dt>=dt_min&&dt<=dt_max&&
   wide(field_rf)*256>=ar&&(wide(field_rf)*256-ar)*270<=wide(line_ticks)*40*256*11&&
   (br-wide(field_rf)*256)*27>=wide(line_ticks)*40*256*after_min_lines&&
   (br-wide(field_rf)*256)*270<=wide(line_ticks)*40*256*122;
 if((dt>wide(line_ticks)&&!bridge)||dr*27*100<dt*40*256*98||dr*27*100>dt*40*256*102)return {};
 // Rate ratios are exact; nominal source PCM remains48kHz. Bounds fit signed128bit.
 const wide numerator=((ar-wide(origin)*256)*tick_den*dt+dr*off)*3+wide(87903)*256*tick_den*dt;
 const wide q=numerator*4096/(wide(2500)*tick_den*dt);
 if(q<0||(q>>20)>UINT64_MAX)return {};
 return {uint64_t(q>>20),uint32_t(q&((1<<20)-1)),true,dt>wide(line_ticks)};
}
struct PCM {int16_t left=0,right=0;uint8_t good=0;};
using Coefficients=std::array<std::array<std::array<int32_t,64>,4>,16>;
inline PCM resample(const Coefficients& table,const PCM* pcm,size_t count,uint64_t first,Position p){
 if(!p.good||p.fraction>=(1u<<20)||p.integer<first)return {};
 uint64_t local=p.integer-first;
 if(count<64||local<31||local>=count||count-local<=32)return {};
 const auto& phase=table[p.fraction>>16];int64_t sub=p.fraction&65535;
 int64_t l=0,r=0;uint8_t good=3;
 for(size_t k=0;k<64;k++){
  int64_t c=phase[3][k];
  for(int j=2;j>=0;j--)c=((c*sub+32768)>>16)+phase[size_t(j)][k];
  const PCM& s=pcm[size_t(local)-31+k];good&=s.good;
  l+=int64_t(s.left)*c;r+=int64_t(s.right)*c;
 }
 auto quant=[](int64_t x){return int16_t(std::clamp((x+(1<<20))>>21,int64_t(-32768),int64_t(32767)));};
 return {good&1?quant(l):int16_t(0),good&2?quant(r):int16_t(0),good};
}
} // namespace audio_tbc
