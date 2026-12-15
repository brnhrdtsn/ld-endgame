#include "efm_audio_first.hpp"
#include <cassert>
#include <iostream>
struct Sink {
 uint64_t frames=0;bool stopped=false,muted=true,fail=false;
 void begin(uint64_t e,uint64_t f,const audio_stream::ReturnFormat&r,bool a){assert(e==3&&f==0&&r.rate==44100&&a);}
 void pcm(uint64_t e,uint64_t f,const audio_return::Sample*p,unsigned n){assert(e==3&&f==frames&&n<=256);if(fail)throw std::runtime_error("injected output fault");for(unsigned k=0;k<n;k++){assert(p[k].left==int16_t(f+k)&&p[k].right==-int16_t(f+k)&&p[k].good==3);}frames+=n;}
 void mute(bool m=true){muted=m;}void stop(){stopped=true;}void check(){}
};
EfmPcmBlock block(unsigned k){EfmPcmBlock b{};b.epoch=3;b.generation=1;b.section_time=k;for(unsigned i=0;i<588;i++){b.samples[2*i]=int16_t(588*k+i);b.samples[2*i+1]=-b.samples[2*i];}return b;}
int main(){for(unsigned n:{1,8}){Sink s;EfmAudioFirst p(s,3,"/tmp/endgame-live-test");for(unsigned k=0;k<n;k++)p.audio(block(k));p.finish();assert(p.frames==n*588&&s.frames==p.frames&&s.stopped&&s.muted);}
 for(unsigned mode=0;mode<3;mode++){Sink s;EfmAudioFirst p(s,3,"/tmp/endgame-live-reject");p.audio(block(0));auto b=block(1);if(mode==0)b.epoch=4;if(mode==1)b.section_time=2;if(mode==2)b.quality[0]=4;bool rejected=false;try{p.audio(b);}catch(...){rejected=true;}assert(rejected);}
 {Sink s;s.fail=true;EfmAudioFirst p(s,3,"/tmp/endgame-live-fault");p.audio(block(0));bool rejected=false;try{p.finish();}catch(...){rejected=true;}assert(rejected&&s.muted&&s.stopped);}
 std::cout<<"PASS LIVE_BRIDGE frames=5292 discontinuity_epoch_quality_and_output_fault=4\n";
}
