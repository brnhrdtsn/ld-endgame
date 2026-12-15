// Native digital PCM timeline. No resampling or output-clock discipline.
#pragma once
#include <array>
#include <cstdint>
namespace digital_audio {
constexpr uint64_t circ_stereo_delay=111*6; // Verified ECMA-130 encoder -> actual decoder.
struct Position {uint64_t frame=0;bool good=false;};
inline Position pcm_first(int32_t section){
 if(section<0||uint64_t(section)*588<circ_stereo_delay)return {};
 return {uint64_t(section)*588-circ_stereo_delay,true};
}
class Timeline {
 using wide=__int128;
 struct Anchor {uint64_t rf;uint8_t fraction;int32_t section;};
 std::array<Anchor,32> anchors{};unsigned head=0,count=0;
 uint64_t generation=0,epoch=0;bool active=false,failed=false;
 static wide quarter(const Anchor&a){return wide(a.rf)*4+a.fraction;}
 public:
 bool begin(uint64_t g,uint64_t e){
  if(!g||(active&&g<=generation)){failed=true;return false;}
  generation=g;epoch=e;active=true;failed=false;head=count=0;return true;
 }
 bool fault()const{return failed;}
 bool reached(uint64_t rf)const{return count&&quarter(anchors[(head+count-1)%32])>=wide(rf)*4;}
 bool push(uint64_t g,uint64_t e,int32_t section,uint64_t rf,uint8_t fraction,bool good){
  if(!active||failed||g!=generation||e!=epoch||fraction>3||section<0){failed=true;return false;}
  if(!good)return true;
  Anchor a{rf,fraction,section};
  if(count){const auto&last=anchors[(head+count-1)%32];if(section<=last.section||quarter(a)<=quarter(last)){failed=true;return false;}}
  if(count==32){head=(head+1)%32;--count;}anchors[(head+count++)%32]=a;return true;
 }
 Position field(uint64_t g,uint64_t e,uint64_t rf,bool odd=false)const{
  if(!active||failed||g!=generation||e!=epoch)return {};
  const wide q=wide(rf)*4;
  for(unsigned i=1;i<count;i++){
   const auto&a=anchors[(head+i-1)%32];const auto&b=anchors[(head+i)%32];
   const wide aq=quarter(a),dr=quarter(b)-aq,ds=wide(b.section)-a.section;
   if(q<aq||q>aq+dr)continue;
   // No extrapolation; refuse long gaps and implausible RF-to-audio rate.
   if(ds>4||dr*75*100<ds*160000000*98||dr*75*100>ds*160000000*102)return {};
   wide numerator=wide(a.section)*588*dr+(q-aq)*ds*588;
   wide value=(2*numerator+dr)/(2*dr)+(odd?61:60);
   if(value<0||value>UINT64_MAX)return {};return {uint64_t(value),true};
  }
  return {};
 }
};
}
