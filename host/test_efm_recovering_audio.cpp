#include "efm_recovering_audio.hpp"
#include <cassert>
#include <vector>
struct Sink {
 std::mutex m;std::condition_variable cv;std::vector<audio_return::Sample> samples;
 bool block_begin=false,entered=false,release=false;
 bool stopped=false,muted=true,fail=false;unsigned begins=0;
 void begin(uint64_t e,uint64_t f,const audio_stream::ReturnFormat&r,bool a){assert(e==3&&f==0&&r.rate==44100&&a);begins++;std::unique_lock lock(m);entered=true;cv.notify_all();if(block_begin)cv.wait(lock,[&]{return release;});}
 void pcm(uint64_t e,uint64_t f,const audio_return::Sample*p,unsigned n){
  std::lock_guard lock(m);assert(e==3&&f==samples.size()&&n&&n<=256);
  if(fail)throw std::runtime_error("injected MMIO fault");
  samples.insert(samples.end(),p,p+n);cv.notify_all();
 }
 void wait(unsigned n){std::unique_lock lock(m);assert(cv.wait_for(lock,std::chrono::seconds(2),[&]{return samples.size()>=n;}));}
 void mute(bool m=true){muted=m;}void stop(){stopped=true;}void check(){}
};
EfmPcmBlock block(int k,uint64_t g=1,uint16_t e=0){EfmPcmBlock b{};b.epoch=e;b.generation=g;b.section_time=k;b.section_rf_good=true;b.section_rf=40000000+uint64_t(k)*1600000/3;
 for(unsigned i=0;i<588;i++){b.samples[2*i]=int16_t(588*k+i);b.samples[2*i+1]=-b.samples[2*i];}return b;}
template<class F>void rejects(F f){bool failed=false;try{f();}catch(...){failed=true;}assert(failed);}
int main(){
 // A deeper startup queue delays presentation without skipping the first samples.
 {Sink s;EfmRecoveringAudio p(s,3,nullptr,8);p.boundary({1,0,0,0,EFM_RESET,0});
  for(int k=0;k<7;++k)p.audio(block(k));
  {std::unique_lock lock(s.m);assert(!s.cv.wait_for(lock,std::chrono::milliseconds(30),[&]{return s.entered;}));}
  p.audio(block(7));s.wait(8*588);p.finish();
  assert(s.begins==1&&p.decoded_frames==8*588&&!p.silence_frames);
  for(unsigned k=0;k<s.samples.size();++k)assert(s.samples[k].left==int16_t(k));
 }
 {Sink s;EfmRecoveringAudio p(s,3,nullptr,8);p.boundary({1,0,0,0,EFM_RESET,0});
  p.audio(block(0));p.finish();assert(p.decoded_frames==588&&s.begins==1);
 }
 {Sink s;rejects([&]{EfmRecoveringAudio p(s,3,nullptr,0);});
  rejects([&]{EfmRecoveringAudio p(s,3,nullptr,33);});}
 for(unsigned reason:{unsigned(EFM_BREAK),EFM_METADATA_BREAK})
 {Sink s;EfmRecoveringAudio p(s,3);p.boundary({1,0,0,0,EFM_RESET,0});for(int k=10;k<14;k++)p.audio(block(k));s.wait(2352);
  p.timing({3,0,1000000,0x10080,999900,1000000,0});
  uint16_t next_epoch=reason==EFM_METADATA_BREAK?0:1;
  p.boundary({2,50000000,0,next_epoch,reason,198});
  for(int k=20;k<25;k++)p.audio(block(k,2,next_epoch));
  p.timing({3,1,1000000+6000ULL*80000000/44100,1,1,0,0});p.finish();
  assert(p.breaks()==1&&p.recovered()==1&&p.silence_frames==4116&&p.decoded_frames==4704);
  assert(s.begins==1&&s.stopped&&s.muted&&s.samples.size()==8820);
  for(size_t i=0;i<s.samples.size();i++){
   auto a=s.samples[i];if(i>=2352&&i<6468)assert(!a.good&&!a.left&&!a.right);
   else assert(a.good==3&&a.left==int16_t(5880+i)&&a.right==-int16_t(5880+i));
  }
 }
 {Sink s;EfmRecoveringAudio p(s,3);p.boundary({1,0,0,0,EFM_RESET,0});for(int k=0;k<8;k++)p.audio(block(k));p.finish();assert(p.silence_frames==0&&p.frames==4704&&s.begins==1);}
 {Sink s;EfmRecoveringAudio p(s,3);p.boundary({1,0,0,0,EFM_RESET,0});p.boundary({2,1,0,1,EFM_BREAK,0});p.finish();assert(!s.begins&&!p.frames);}
 {Sink s;EfmRecoveringAudio p(s,3);p.boundary({1,0,0,0,EFM_RESET,0});rejects([&]{p.boundary({2,0,1,1,EFM_BREAK|EFM_LOSS,0});});}
 {Sink s;s.fail=true;EfmRecoveringAudio p(s,3);p.boundary({1,0,0,0,EFM_RESET,0});p.audio(block(0));rejects([&]{p.finish();});assert(s.muted&&s.stopped);}
 // Before-start queued data is invalidated atomically by a break.
 {Sink s;EfmRecoveringAudio p(s,3);p.boundary({1,0,0,0,EFM_RESET,0});for(int k=10;k<13;k++)p.audio(block(k));
  p.boundary({2,50000000,0,1,EFM_BREAK,0});for(int k=20;k<25;k++)p.audio(block(k,2,1));p.finish();
  assert(p.discarded_blocks==3&&p.frames==2352&&p.silence_frames==0);assert(s.samples[0].left==int16_t(21*588));
 }
 // A boundary during hardware begin must not deadlock waiting for a startup stamp.
 {Sink s;s.block_begin=true;EfmRecoveringAudio p(s,3);p.boundary({1,0,0,0,EFM_RESET,0});for(int k=10;k<14;k++)p.audio(block(k));
  {std::unique_lock lock(s.m);assert(s.cv.wait_for(lock,std::chrono::seconds(2),[&]{return s.entered;}));}
  p.boundary({2,50000000,0,1,EFM_BREAK,0});for(int k=20;k<25;k++)p.audio(block(k,2,1));
  {std::lock_guard lock(s.m);s.release=true;s.cv.notify_all();}s.wait(256);
  p.timing({3,0,1000000+6000ULL*80000000/44100,0x10080,999900,1000000,0});p.finish();
  assert(p.frames==8820&&p.silence_frames==6212&&s.begins==1);
 }
 // Continued absence emits bounded full packets, not one tiny MMIO per timing event.
 {Sink s;EfmRecoveringAudio p(s,3);p.boundary({1,0,0,0,EFM_RESET,0});for(int k=10;k<14;k++)p.audio(block(k));s.wait(2352);
  p.timing({3,0,1000000,0x10080,999900,1000000,0});p.boundary({2,50000000,0,1,EFM_BREAK,0});
  p.timing({3,1,1000000+5000ULL*80000000/44100,1,1,0,0});s.wait(6448);p.finish();
  assert(p.frames==6448&&p.silence_frames==4096);for(size_t i=2352;i<s.samples.size();i++)assert(!s.samples[i].good);
 }
 // Reference decoding may pause without an EFM BREAK (out-of-order Q sections).
 {Sink s;EfmRecoveringAudio p(s,3);p.boundary({1,0,0,0,EFM_RESET,0});for(int k=10;k<14;k++)p.audio(block(k));s.wait(2352);
  p.timing({3,0,1000000,0x10080,999900,1000000,0});p.timing({3,1,1000000+5000ULL*80000000/44100,1,1,0,0});s.wait(6448);
  for(int k=14;k<24;k++){p.audio(block(k));}
  p.finish();
  assert(p.breaks()==0&&p.silence_frames==4096&&p.frames==8232&&p.late_blocks==6&&s.begins==1);
  for(size_t i=2352;i<6448;i++)assert(!s.samples[i].good);
  for(size_t i=6448;i<s.samples.size();i++)assert(s.samples[i].left==int16_t(5880+i)&&s.samples[i].good==3);
 }
 std::cout<<"PASS recovering bridge: 8820 exact timeline frames, silence gap, one output epoch, no-break exactness, pre-acquisition EOF, fatal loss/MMIO\n";
}
