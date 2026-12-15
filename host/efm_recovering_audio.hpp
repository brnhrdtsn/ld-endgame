// Opt-in recovery: retain the original presentation origin and PCM sequence.
#pragma once
#include "efm_recovery_timeline.hpp"
#include "../hps/audio_return_writer.hpp"
#include "../hps/audio_timing_events.hpp"
#include <thread>
#include <mutex>
#include <condition_variable>
#include <exception>
#include <chrono>
#include <algorithm>
#include <iostream>
template<class Sink> class EfmRecoveringAudio {
 Sink& sink;uint64_t epoch;void(*setup)();
 std::array<EfmPcmBlock,32> queue{};unsigned rd=0,size=0;
 const unsigned startup_sections;
 std::mutex mutex;std::condition_variable changed;std::thread worker;
 bool ended=false,cancelled=false,have=false,stamp=false;
 int32_t base=0,last_section=0;uint64_t generation=0,latest_cycles=0,stamp_cycles=0,stamp_frame=0;
 std::exception_ptr error;EfmRecoveryTimeline timeline;
 // A small lead only, never speculative silence filling the whole hardware ring.
 uint64_t silence_limit()const{
  if(!stamp||latest_cycles<stamp_cycles)return 0;
  const auto n=static_cast<unsigned __int128>(latest_cycles-stamp_cycles)*44100/80000000+stamp_frame+1536;
  if(n>UINT64_MAX)throw std::runtime_error("recovery clock overflow");
  return uint64_t(n);
 }
 void run(){bool active=false;try{
  if(setup)setup();
  EfmPcmBlock first;
  {std::unique_lock lock(mutex);changed.wait(lock,[&]{return size>=startup_sections||ended||cancelled;});if(cancelled||!size)return;
   first=queue[rd];base=first.section_time;if(!ended)started_before_eof=true;}
  audio_stream::ReturnFormat format;format.source=audio_stream::Source::digital_pcm;format.rate=44100;
  sink.begin(epoch,0,format,true);active=true;
  // Commit the first selected packet even if a boundary arrives during begin().
  // Otherwise a cleared startup queue could wait forever for its own startup stamp.
  std::array<audio_return::Sample,256> initial{};
  for(unsigned k=0;k<256;k++){unsigned j=2*k;initial[k]={first.samples[j],first.samples[j+1],uint8_t((!(first.quality[j]&1))|((!(first.quality[j+1]&1))<<1))};}
  sink.pcm(epoch,0,initial.data(),256);{std::lock_guard lock(mutex);frames=decoded_frames=256;}
  sink.mute(false);
  for(;;){
   std::array<audio_return::Sample,256> packet{};unsigned n=0;bool silent=true,done=false;
   {std::unique_lock lock(mutex);
    for(;;){
     if(cancelled||(!size&&ended)){done=true;break;}
     while(size){
      const auto&b=queue[rd];const int64_t first=(int64_t(b.section_time)-base)*588;
      if(first<0||uint64_t(first)+588<=frames){rd=(rd+1)%queue.size();--size;++late_blocks;continue;}
      if(uint64_t(first)<=frames){
       unsigned offset=unsigned(frames-uint64_t(first));n=std::min(256U,588-offset);silent=false;
       for(unsigned k=0;k<n;k++){unsigned j=2*(offset+k);packet[k]={b.samples[j],b.samples[j+1],uint8_t((!(b.quality[j]&1))|((!(b.quality[j+1]&1))<<1))};}
       if(offset+n==588){rd=(rd+1)%queue.size();--size;}break;
      }
      break;
     }
     if(n)break;
     if(stamp){
      auto limit=silence_limit();
      if(size){auto first=uint64_t((int64_t(queue[rd].section_time)-base)*588);limit=std::min(limit,first);}
      if(limit>frames&&(limit-frames>=256||(size&&limit==uint64_t((int64_t(queue[rd].section_time)-base)*588)))){n=unsigned(std::min<uint64_t>(256,limit-frames));break;}
     }
     if(ended){tail_discarded+=size;rd=size=0;done=true;break;}
     changed.wait(lock);
    }
    if(!ended&&!done)started_before_eof=true;
   }
   if(done)break;
   // Single MMIO owner. At most the packet already handed off can precede a break.
   sink.pcm(epoch,frames,packet.data(),n);{std::lock_guard lock(mutex);frames+=n;if(silent)silence_frames+=n;else decoded_frames+=n;}
  }
  bool drain;{std::lock_guard lock(mutex);drain=!cancelled;}
  if(drain)for(int k=0;k<15;k++){std::this_thread::sleep_for(std::chrono::milliseconds(10));sink.check();}
  sink.mute();sink.stop();
 }catch(...){ {std::lock_guard lock(mutex);std::cerr<<"recovery output stopped frames="<<frames<<" silence="<<silence_frames<<" stamp="<<stamp<<" limit="<<silence_limit()<<"\n";}if(active)try{sink.mute();sink.stop();}catch(...){}std::lock_guard lock(mutex);error=std::current_exception();}}
 public:
 uint64_t received_blocks=0,qualified_blocks=0;
 uint64_t frames=0,decoded_frames=0,silence_frames=0,late_blocks=0,discarded_blocks=0,tail_discarded=0;
 unsigned peak=0;bool started_before_eof=false;
 EfmRecoveringAudio(Sink&s,uint64_t e,void(*f)()=nullptr,unsigned startup_blocks=4)
     :sink(s),epoch(e),setup(f),startup_sections(startup_blocks){
  if(!e)throw std::runtime_error("zero audio epoch");
  if(!startup_sections||startup_sections>queue.size())throw std::runtime_error("invalid EFM startup depth");
  worker=std::thread([this]{run();});
 }
 ~EfmRecoveringAudio(){if(worker.joinable()){{std::lock_guard lock(mutex);cancelled=true;}changed.notify_all();worker.join();}}
 void boundary(const EfmBoundary&b){std::lock_guard lock(mutex);if(error)std::rethrow_exception(error);timeline.boundary(b);
  if(generation){discarded_blocks+=size;rd=size=0;have=false;
   if(b.reason==EFM_METADATA_BREAK||timeline.breaks<=4||timeline.breaks%256==0)std::cerr<<"EFM audio break reason="<<b.reason<<" generation="<<b.generation<<" rf="<<b.source<<" submitted="<<frames<<" silence_limit="<<silence_limit()<<"\n";}
  generation=b.generation;changed.notify_one();
 }
 void timing(const audio_timing::Event&e){std::lock_guard lock(mutex);if(error)std::rethrow_exception(error);
  if(e.epoch!=epoch||e.cycles<latest_cycles)throw std::runtime_error("recovery timing epoch/order");
  latest_cycles=e.cycles;
  if(e.startup()){
   if(stamp||!(e.flags&0x10000)||e.field_rf>e.cycles)throw std::runtime_error("unqualified audio startup stamp");
   stamp=true;stamp_cycles=e.field_rf;stamp_frame=e.display_rf;std::cerr<<"audio startup cycles="<<stamp_cycles<<" frame="<<stamp_frame<<"\n";
  }
  changed.notify_one();
 }
 void audio(const EfmPcmBlock&b){std::lock_guard lock(mutex);if(error)std::rethrow_exception(error);
  if(ended||cancelled)throw std::runtime_error("closed audio recovery");
  for(auto q:b.quality)if(q>3)throw std::runtime_error("audio recovery quality");
  ++received_blocks;if(b.section_rf_good)++qualified_blocks;
  if(received_blocks<=4)std::cerr<<"EFM PCM section="<<b.section_time<<" rf="<<b.section_rf<<" qualified="<<b.section_rf_good<<" generation="<<b.generation<<"\n";
  auto before=timeline.recovered;if(!timeline.audio(b))return;
  if(timeline.recovered!=before)std::cerr<<"EFM reacquired generation="<<b.generation<<" section="<<b.section_time<<" rf="<<b.section_rf<<"\n";
  if(have&&int64_t(b.section_time)!=int64_t(last_section)+1)throw std::runtime_error("unmarked PCM discontinuity");
  if(size==queue.size())throw std::runtime_error("audio recovery queue overflow");
  last_section=b.section_time;have=true;queue[(rd+size)%queue.size()]=b;++size;peak=std::max(peak,size);changed.notify_one();
 }
 void progress(){std::lock_guard lock(mutex);std::cerr<<"audio_progress frames="<<frames<<" decoded="<<decoded_frames<<" silence="<<silence_frames<<" breaks="<<timeline.breaks<<" metadata_breaks="<<timeline.metadata_breaks<<" reacquired="<<timeline.recovered<<" queue="<<size<<" core_cycles="<<latest_cycles<<"\n";}
 void finish(){{std::lock_guard lock(mutex);ended=true;}changed.notify_all();if(worker.joinable())worker.join();if(error)std::rethrow_exception(error);}
 uint64_t breaks()const{return timeline.breaks;}uint64_t recovered()const{return timeline.recovered;}
};
