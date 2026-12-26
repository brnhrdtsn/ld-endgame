// Bounded PCM output worker for analog audio-first playback.
#pragma once
#include "../hps/audio_return_writer.hpp"
#include "audio_startup_trace.hpp"
#include <thread>
#include <atomic>
#include <algorithm>
#include <mutex>
#include <condition_variable>
#include <exception>
#include <stdexcept>
#include <chrono>
template<class Sink> class AnalogAudioFirst {
 struct Packet {uint64_t first=0;unsigned n=0;std::array<audio_return::Sample,256> samples{};};
 AudioStartupTrace* trace;
 Sink& sink;uint64_t epoch,next=0;bool muted;unsigned prefill;
 audio_stream::ReturnFormat format;
 std::array<Packet,64> queue{};unsigned rd=0,size=0;
 std::mutex mutex;std::condition_variable changed;std::thread worker;
 bool ended=false;std::atomic<bool> cancelled{false};std::exception_ptr error;void(*setup)();
 void run(){try{
  if(setup)setup();
  {std::unique_lock lock(mutex);changed.wait(lock,[&]{return size>=prefill||ended||cancelled;});if(cancelled)return;}
  if(trace)trace->add("begin_before",epoch,prefill);
  sink.begin(epoch,0,format,true);if(trace)trace->add("begin_after",epoch);bool audible=false;
  for(;;){Packet p;
   {std::unique_lock lock(mutex);changed.wait(lock,[&]{return size||ended||cancelled;});if(cancelled)break;if(!size&&ended)break;
    p=queue[rd];rd=(rd+1)%queue.size();--size;changed.notify_one();}
   if(!audible&&trace)trace->add("first_pcm_before",p.first,p.n);
   sink.pcm(epoch,p.first,p.samples.data(),p.n);
   if(!audible&&trace)trace->add("first_pcm_after",p.first,p.n);
   if(!audible){if(trace)trace->add("mute_before",muted);sink.mute(muted);if(trace)trace->add("mute_after",muted);audible=true;}
  }
  if(!cancelled)for(int i=0;i<15;i++){std::this_thread::sleep_for(std::chrono::milliseconds(10));sink.check();}
  sink.mute();sink.stop();
 }catch(...){try{sink.mute();sink.stop();}catch(...){}std::lock_guard lock(mutex);error=std::current_exception();changed.notify_all();}}
 public:
 unsigned peak=0;
 static audio_stream::ReturnFormat default_format(){
  audio_stream::ReturnFormat f;f.rate=44100;f.source=audio_stream::Source::analog;return f;
 }
 AnalogAudioFirst(Sink&s,uint64_t e,bool m=false,void(*fn)()=nullptr,unsigned prefill_packets=32,AudioStartupTrace* startup_trace=nullptr,audio_stream::ReturnFormat fmt=default_format()):trace(startup_trace),sink(s),epoch(e),muted(m),prefill(prefill_packets),format(fmt),setup(fn){if(!e||!prefill||prefill>queue.size())throw std::invalid_argument("audio epoch/prefill");worker=std::thread([this]{run();});}
 ~AnalogAudioFirst(){if(worker.joinable()){{std::lock_guard lock(mutex);cancelled=true;}changed.notify_all();worker.join();}}
 void pcm(uint64_t first,const audio_return::Sample* samples,unsigned n){
  std::unique_lock lock(mutex);
  changed.wait(lock,[&]{return size<queue.size()||ended||cancelled||bool(error);});
  if(error)std::rethrow_exception(error);
  if(ended||cancelled||size==queue.size()||!n||n>256||first!=next||next>UINT64_MAX-n)throw std::runtime_error("analog output queue/sequence");
  for(unsigned i=0;i<n;i++)if(samples[i].good>3)throw std::invalid_argument("analog validity");
  auto&p=queue[(rd+size)%queue.size()];p.first=first;p.n=n;std::copy(samples,samples+n,p.samples.begin());++size;next+=n;peak=std::max(peak,size);changed.notify_one();
 }
 void finish(){{std::lock_guard lock(mutex);ended=true;}changed.notify_all();if(worker.joinable())worker.join();if(error)std::rethrow_exception(error);}
};
