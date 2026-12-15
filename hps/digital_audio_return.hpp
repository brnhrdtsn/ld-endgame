// Bounded bridge from live EFM PCM callbacks/timing events to shared PCM return.
#pragma once
#include "digital_audio_timeline.hpp"
#include "audio_return_writer.hpp"
#include "audio_timing_events.hpp"
#include "../host/efm_incremental.h"
#include <algorithm>
namespace digital_audio {
template<class Sink> class Return {
 Sink& sink;Timeline timeline;
 std::array<audio_return::Sample,16384> pcm{};std::array<uint64_t,32> fields{};
 unsigned rd=0,size=0,fr=0,fn=0;uint64_t epoch,generation=0,efm_epoch=0,next=0,sent=0,ordinal=0,last_field=0,last_display=0;
 bool started=false,have_field=false,have_display=false,failed=false;
 [[noreturn]] void fail(){failed=true;throw std::runtime_error("digital return discontinuity/capacity");}
 public:
 uint64_t received=0,delivered=0,mapped=0,unsupported=0,late=0;unsigned peak=0;
 Return(Sink& s,uint64_t e):sink(s),epoch(e){if(!e)fail();}
 bool fault()const{return failed;}
 void audio(const EfmPcmBlock& b){
  if(failed)fail();auto first=pcm_first(b.section_time);
  if(!first.good||size+588>pcm.size())fail();
  for(auto q:b.quality)if(q>3)fail();
  if(started&&(b.generation!=generation||b.epoch!=efm_epoch||first.frame!=next))fail();
  if(!started){
   generation=b.generation;efm_epoch=b.epoch;
   if(!timeline.begin(generation,efm_epoch))fail();
   audio_stream::ReturnFormat format;format.source=audio_stream::Source::digital_pcm;format.rate=44100;
   sink.begin(epoch,first.frame,format);next=sent=first.frame;started=true;
  }
  if(!timeline.push(generation,efm_epoch,b.section_time,b.section_rf,b.section_fraction,b.section_rf_good))fail();
  for(unsigned i=0;i<588;i++)pcm[(rd+size+i)%pcm.size()]={b.samples[2*i],b.samples[2*i+1],uint8_t((!(b.quality[2*i]&1))|((!(b.quality[2*i+1]&1))<<1))};
  size+=588;next+=588;received+=588;peak=std::max(peak,size);pump();
 }
 void timing(const audio_timing::Event&e){
  if(failed||e.epoch!=epoch)fail();
  if(e.flags&4){if(!have_display||e.display_rf>last_display)last_display=e.display_rf;have_display=true;}
  if((e.flags&34)==34){
   if(have_field&&e.field_rf<=last_field)fail();if(fn==fields.size())fail();
   last_field=e.field_rf;have_field=true;fields[(fr+fn++)%fields.size()]=e.field_rf;
  }
  pump();
 }
 void pump(){
  if(failed||!started)return;
  while(fn&&timeline.reached(fields[fr])){
   auto rf=fields[fr];auto p=timeline.field(generation,efm_epoch,rf);
   if(have_display&&rf<=last_display)late++;
   else if(!p.good)unsupported++;
   else {sink.map(epoch,rf,ordinal++,p.frame-60);mapped++;}
   fr=(fr+1)%fields.size();fn--;
  }
  while(size&&sink.ready()){
   std::array<audio_return::Sample,256> packet{};unsigned n=std::min(size,256U);
   for(unsigned i=0;i<n;i++)packet[i]=pcm[(rd+i)%pcm.size()];
   sink.pcm(epoch,sent,packet.data(),n);rd=(rd+n)%pcm.size();size-=n;sent+=n;delivered+=n;
  }
 }
 bool drained()const{return size==0;}
};
}
