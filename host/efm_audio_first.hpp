// Bounded audio-first bridge; no video mapping or sample-rate conversion.
#pragma once
#include "efm_incremental.h"
#include "../hps/audio_return_writer.hpp"
#include <thread>
#include <mutex>
#include <condition_variable>
#include <exception>
#include <fstream>
#include <chrono>
template<class Sink> class EfmAudioFirst {
 Sink& sink; uint64_t epoch; std::array<EfmPcmBlock,32> queue{};
 std::mutex mutex;std::condition_variable changed;std::thread worker;
 void (*setup)()=nullptr;
 unsigned rd=0,size=0;bool ended=false,cancelled=false;std::exception_ptr error;
 bool have=false;uint64_t generation=0;uint16_t source_epoch=0;int32_t section=0;
 std::ofstream pcm,quality;
 void run(){try{if(setup)setup();
  {std::unique_lock lock(mutex);changed.wait(lock,[&]{return size>=4||ended||cancelled;});if(cancelled)return;}
  audio_stream::ReturnFormat f;f.source=audio_stream::Source::digital_pcm;f.rate=44100;
  sink.begin(epoch,0,f,true);bool audible=false;
  for(;;){EfmPcmBlock b;
   {std::unique_lock lock(mutex);changed.wait(lock,[&]{return size||ended||cancelled;});if(cancelled)break;if(!size&&ended)break;
    b=queue[rd];rd=(rd+1)%queue.size();--size;if(!ended)started_before_eof=true;}
   for(unsigned offset=0;offset<588;){unsigned n=std::min(256U,588-offset);std::array<audio_return::Sample,256> packet{};
    for(unsigned i=0;i<n;i++){unsigned k=2*(offset+i);packet[i]={b.samples[k],b.samples[k+1],uint8_t((!(b.quality[k]&1))|((!(b.quality[k+1]&1))<<1))};}
    sink.pcm(epoch,frames,packet.data(),n);frames+=n;offset+=n;if(!audible){sink.mute(false);audible=true;}
   }
   pcm.write(reinterpret_cast<const char*>(b.samples),sizeof(b.samples));quality.write(reinterpret_cast<const char*>(b.quality),sizeof(b.quality));
   if(!pcm||!quality)throw std::runtime_error("PCM evidence write");
  }
  bool drain;{std::lock_guard lock(mutex);drain=!cancelled;}
  if(drain)for(int k=0;k<15;k++){std::this_thread::sleep_for(std::chrono::milliseconds(10));sink.check();}
  sink.mute();sink.stop();pcm.flush();quality.flush();
 }catch(...){try{sink.mute();sink.stop();}catch(...){}std::lock_guard lock(mutex);error=std::current_exception();}}
 public:
 uint64_t frames=0;unsigned peak=0;bool started_before_eof=false;
 EfmAudioFirst(Sink&s,uint64_t e,const char*stem,void(*thread_setup)()=nullptr,bool evidence=true):sink(s),epoch(e),setup(thread_setup),pcm(evidence?std::string(stem)+".pcm":"/dev/null",std::ios::binary),quality(evidence?std::string(stem)+".quality":"/dev/null",std::ios::binary){if(!e||!pcm||!quality)throw std::runtime_error("audio-first initialization");worker=std::thread([this]{run();});}
 ~EfmAudioFirst(){if(worker.joinable()){{std::lock_guard lock(mutex);cancelled=true;}changed.notify_all();worker.join();}}
 void audio(const EfmPcmBlock&b){std::lock_guard lock(mutex);if(error)std::rethrow_exception(error);
  if(ended||cancelled||size==queue.size()||!b.generation)throw std::runtime_error("audio-first queue/epoch");
  // ESH session epoch is checked by Reader; EFM has its own source epoch.
  if(have&&(b.generation!=generation||b.epoch!=source_epoch||int64_t(b.section_time)!=int64_t(section)+1))throw std::runtime_error("audio-first discontinuity");
  for(auto q:b.quality)if(q>3)throw std::runtime_error("audio-first quality");
  generation=b.generation;source_epoch=b.epoch;section=b.section_time;have=true;queue[(rd+size)%queue.size()]=b;++size;peak=std::max(peak,size);changed.notify_one();
 }
 void finish(){{std::lock_guard lock(mutex);ended=true;}changed.notify_all();if(worker.joinable())worker.join();if(error)std::rethrow_exception(error);if(!frames)throw std::runtime_error("no digital PCM");}
};
