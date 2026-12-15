#include "analog_audio_first.hpp"
#include <vector>
#include <cassert>
#include <iostream>
struct Sink {
 std::vector<audio_return::Sample> values;bool began=false,stopped=false;uint64_t next=0;
 void begin(uint64_t e,uint64_t first,const audio_stream::ReturnFormat&f,bool af){assert(e==7&&first==0&&f.rate==44100&&f.source==audio_stream::Source::analog&&af);began=true;}
 void pcm(uint64_t e,uint64_t first,const audio_return::Sample*p,unsigned n){assert(began&&e==7&&first==next);values.insert(values.end(),p,p+n);next+=n;}
 void mute(bool=true){} void stop(){stopped=true;}void check(){}
};
int main(){for(unsigned prefill:{12u,32u,64u})for(unsigned count:{1u,545u,3000u,7000u,12000u}){
 AudioStartupTrace trace;Sink s;AnalogAudioFirst<Sink> w(s,7,false,nullptr,prefill,&trace);std::array<audio_return::Sample,256> p{};
 for(unsigned first=0;first<count;){unsigned n=std::min(256u,count-first);for(unsigned i=0;i<n;i++)p[i]={int16_t(first+i),int16_t(-int(first+i)),uint8_t((first+i)%4)};w.pcm(first,p.data(),n);first+=n;}
 w.finish();assert(trace.size()==6);
 if(prefill==12&&count==1){trace.save("tmp/audio-selected-hardware/startup-trace-test.csv");std::ifstream in("tmp/audio-selected-hardware/startup-trace-test.csv");std::string line;std::getline(in,line);uint64_t previous=0;for(const char* kind:{"begin_before","begin_after","first_pcm_before","first_pcm_after","mute_before","mute_after"}){assert(bool(std::getline(in,line)));assert(line.substr(0,line.find(','))==kind);auto ns=std::stoull(line.substr(line.find(',')+1));assert(ns>=previous);previous=ns;}assert(!std::getline(in,line));}
 assert(s.stopped&&s.values.size()==count);for(unsigned i=0;i<count;i++)assert(s.values[i].left==int16_t(i)&&s.values[i].right==int16_t(-int(i))&&s.values[i].good==i%4);
 }
 {Sink s;AnalogAudioFirst<Sink>w(s,7);audio_return::Sample p{};bool bad=false;try{w.pcm(1,&p,1);}catch(...){bad=true;}assert(bad);}
 for(unsigned prefill:{0u,65u}){Sink s;bool bad=false;try{AnalogAudioFirst<Sink>w(s,7,false,nullptr,prefill);}catch(const std::invalid_argument&){bad=true;}assert(bad);}
 {AudioStartupTrace trace;std::thread a([&]{for(int i=0;i<1000;i++)trace.add("a");});for(int i=0;i<1000;i++)trace.add("b");a.join();assert(trace.size()==256);}
 std::cout<<"PASS analog output worker 67638 exact frames, short-tail, ordering, cancellation\n";
}
