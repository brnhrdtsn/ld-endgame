// Analog-only streaming timeline. Call produce only when downstream has capacity.
#pragma once
#include "audio_tbc.hpp"
#include "audio_timing_events.hpp"
#include <array>
#include <functional>
#include <stdexcept>
namespace analog_timeline {
using audio_tbc::wide;using audio_tbc::Anchor;using audio_tbc::PCM;
struct FieldTime {uint64_t frame=0;bool good=false;};
inline FieldTime field_time(const Anchor&a,const Anchor&b,uint64_t rf,uint32_t rate=48000,uint32_t line_ticks=1716){
 if((rate!=48000&&rate!=44100)||(line_ticks!=1716&&line_ticks!=1728))return {};
 wide ar=wide(a.rf)*256+a.phase,br=wide(b.rf)*256+b.phase,dr=br-ar,dt=wide(b.tick)-a.tick;
 wide before=wide(rf)*256-ar,after=br-wide(rf)*256;
 wide dt_min=wide(line_ticks)*(line_ticks==1728?8:9),dt_max=wide(line_ticks)*13;
 wide after_min_lines=line_ticks==1728?7:8;
 bool bridge=dt>=dt_min&&dt<=dt_max&&before>=0&&before<(1<<24)&&after>=0&&after<(1<<24)&&
  before*270<=wide(line_ticks)*40*256*11&&
  after*27>=wide(line_ticks)*40*256*after_min_lines&&
  after*270<=wide(line_ticks)*40*256*122;
 if(!a.good||!b.good||a.epoch!=b.epoch||dt<=0||dt>dt_max||dr<=0||dr>=(1<<24)||before<0||after<0||
  (dt>wide(line_ticks)&&!bridge)||dt*980*1024>dr*2700||dr*2700>dt*1020*1024)return {};
 wide numerator=wide(rate)*(wide(a.tick)*dr+before*dt),denominator=27000000*dr;
 wide value=(2*numerator+denominator)/(2*denominator);
 if(value>UINT64_MAX)return {};return {uint64_t(value),true};
}
struct Output {uint64_t epoch=0,frame=0;PCM pcm{};bool estimated=false;};
struct Mapping {uint64_t epoch=0,rf=0,field=0,frame=0;};
struct Display {uint64_t epoch=0,field=0,frame=0;bool good=false;};
class Timeline {
 struct Pair {Anchor a,b;uint64_t field=0;bool field_good=false;};
 struct Field {uint64_t rf=0,frame=0,ordinal=0;bool good=false;};
 const audio_tbc::Coefficients& coeff;
 const uint32_t output_rate;
 const uint32_t line_ticks;
 std::function<PCM(const PCM*,uint32_t)> short_filter;
 std::array<PCM,512> source{};std::array<Pair,64> pairs{};std::array<Field,8> fields{};
 uint64_t epoch=0,origin=0,source_count=0,media_frame=0,pending_rf=0,field_ordinal=0;
 size_t wp=0,rp=0,count=0,field_wp=0;Anchor last{};
 bool active=false,ever=false,failed=false,have_anchor=false,pending=false;
 public:
 uint64_t expired=0,unsupported=0,anchor_peak=0;
 explicit Timeline(const audio_tbc::Coefficients& c,uint32_t rate=48000,
                   std::function<PCM(const PCM*,uint32_t)> filter={},uint32_t ticks_per_line=1716)
  :coeff(c),output_rate(rate),line_ticks(ticks_per_line),short_filter(filter){
  if(rate!=48000&&rate!=44100)throw std::invalid_argument("unsupported analog output rate");
  if(line_ticks!=1716&&line_ticks!=1728)throw std::invalid_argument("unsupported video line ticks");
 }
 bool fault()const{return failed;}
 void discontinuity(){failed=true;}
 bool begin(uint64_t e,uint64_t rf){
  if(ever&&e<=epoch){failed=true;return false;}
  epoch=e;origin=rf;ever=active=true;failed=have_anchor=pending=false;source_count=media_frame=field_ordinal=0;
  wp=rp=count=field_wp=0;expired=unsupported=anchor_peak=0;fields={};return true;
 }
 bool pcm(uint64_t e,uint64_t frame,PCM value){
  if(!active||failed)return false;
  if(e!=epoch||frame!=source_count||frame==UINT64_MAX||value.good>3){failed=true;return false;}
  source[frame%256]=source[frame%256+256]=value;source_count++;return true;
 }
 bool field(uint64_t e,uint64_t rf,bool good=true){
  if(!active||failed)return false;if(e!=epoch){failed=true;return false;}
  if(good){pending=true;pending_rf=rf;}return true;
 }
 bool edge(uint64_t e,uint64_t rf,uint8_t phase,bool good=true,bool locked=true){
  if(!active||failed)return false;if(e!=epoch){failed=true;return false;}
  if(!good||!locked)return true;
  if(!have_anchor){last={0,rf,epoch,phase,true};have_anchor=true;pending=false;return true;}
  wide delta=(wide(rf)*256+phase)-(wide(last.rf)*256+last.phase);
  const uint64_t unit=uint64_t(line_ticks)*40ULL*256ULL;
  wide steps=(delta*27+unit/2)/unit;
  if(delta<=0||rf<last.rf||rf-last.rf>65535||steps<1||steps>13||last.tick>UINT64_MAX-uint64_t(steps)*line_ticks||count==64){failed=true;return false;}
  Anchor next{last.tick+uint64_t(steps)*line_ticks,rf,epoch,phase,true};
  bool fg=pending&&pending_rf>=last.rf&&pending_rf<=rf&&pending_rf-last.rf<=65535;
  pairs[wp]={last,next,pending_rf,fg};wp=(wp+1)%64;count++;anchor_peak=std::max<uint64_t>(anchor_peak,count);
  if(fg){auto f=field_time(last,next,pending_rf,output_rate,line_ticks);if(f.good){if(field_ordinal==UINT64_MAX){failed=true;return false;}fields[field_wp]={pending_rf,f.frame,field_ordinal++,true};field_wp=(field_wp+1)%8;}pending=false;}
  last=next;return true;
 }
 bool produce(Output& out){
  if(!active||failed)return false;
  while(count){
   const auto& p=pairs[rp];
   if(wide(media_frame)*27000000>=wide(p.b.tick)*output_rate){rp=(rp+1)%64;count--;continue;}
   if(media_frame==UINT64_MAX){failed=true;return false;}
   auto position=audio_tbc::map(origin,epoch,media_frame,p.a,p.b,p.field_good,p.field,epoch,output_rate,line_ticks);
   PCM value{};
   if(position.good){
    if(position.integer>UINT64_MAX-32||position.integer+32>=source_count)return false;
    uint64_t oldest=source_count>256?source_count-256:0;
    if(position.integer<31||position.integer-31<oldest)expired++;
     else {
      const auto* window=source.data()+(position.integer-31)%256;
      if(short_filter)value=short_filter(window,position.fraction);
      else value=audio_tbc::resample(coeff,window,64,position.integer-31,position);
     }
   }else unsupported++;
   out={epoch,media_frame++,value,position.estimated};return true;
  }
  return false;
 }
 // Reader must validate wire sequence/canonical fields first. Field precedes edge in a combined record.
 bool timing(const audio_timing::Event& event,Display& display){
  display={};if(!active||failed||event.epoch!=epoch){failed=true;return false;}
  if((event.flags&2)&&!field(event.epoch,event.field_rf,event.flags&32))return false;
  if((event.flags&1)&&!edge(event.epoch,event.edge_rf,uint8_t(event.flags>>8),event.flags&8,event.flags&16))return false;
  if(event.flags&4)display=displayed(event.epoch,event.display_rf,event.flags&64);
  return true;
 }
 // Publish as soon as the bracketing edge qualifies a field, before display.
 // Callers track the next ordinal. A miss means that the bounded history was
 // overrun; never substitute a newer map for a lost ordinal.
 uint64_t mapping_count()const{return active&&!failed?field_ordinal:0;}
 bool mapping_at(uint64_t ordinal,Mapping& out)const{
  if(!active||failed)return false;
  for(const auto& f:fields)if(f.good&&f.ordinal==ordinal){out={epoch,f.rf,f.ordinal,f.frame};return true;}
  return false;
 }
 Display displayed(uint64_t e,uint64_t rf,bool odd)const{
  if(!active||failed||e!=epoch)return {};
  for(const auto& f:fields)if(f.good&&f.rf==rf){//44.1 offsets preserve approximately the old delay; physical lip-sync unqualified.
  uint64_t offset=output_rate==44100?(odd?61:60):(odd?66:65);
   if(f.frame>UINT64_MAX-offset)return {};return {epoch,f.ordinal,f.frame+offset,true};}
  return {};
 }
};
}
