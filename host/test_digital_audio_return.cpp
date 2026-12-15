#include "../hps/digital_audio_return.hpp"
#include <fstream>
#include <vector>
#include <iostream>
struct Sink{
 std::vector<audio_return::Sample> samples;std::vector<uint64_t> maps;uint64_t next=0;bool capacity=true;
 bool ready(){return capacity;}
 void begin(uint64_t,uint64_t first,const audio_stream::ReturnFormat&f){if(f.rate!=44100)throw std::runtime_error("rate");next=first;}
 void map(uint64_t,uint64_t,uint64_t ordinal,uint64_t base){if(ordinal!=maps.size())throw std::runtime_error("map sequence");maps.push_back(base);}
 void pcm(uint64_t,uint64_t first,const audio_return::Sample*p,unsigned n){if(first!=next)throw std::runtime_error("PCM sequence");samples.insert(samples.end(),p,p+n);next+=n;}
};
int main(int argc,char**argv){if(argc!=4)return 2;
 std::ifstream rf(argv[1]),pcm(argv[2],std::ios::binary),ff(argv[3]);std::vector<uint64_t> fields;uint64_t f;while(ff>>f)fields.push_back(f);
 Sink sink;digital_audio::Return<Sink> stream(sink,5);EfmPcmBlock b{};unsigned good,frac;size_t field=0,blocks=0;
 while(rf>>b.generation>>b.epoch>>b.section_time>>b.section_rf>>frac>>good){
  b.section_fraction=frac;b.section_rf_good=good;pcm.read(reinterpret_cast<char*>(b.samples),sizeof(b.samples));if(!pcm)throw std::runtime_error("fixture");
  while(field<fields.size()&&fields[field]<=b.section_rf){audio_timing::Event e{};e.epoch=5;e.flags=34;e.field_rf=fields[field++];stream.timing(e);}
  sink.capacity=(blocks++%4)==0;stream.audio(b);
 }
 sink.capacity=true;stream.pump();if(!stream.drained()||stream.delivered!=18816||stream.mapped<10)throw std::runtime_error("coverage");
 pcm.clear();pcm.seekg(0);for(auto s:sink.samples){int16_t x[2];pcm.read(reinterpret_cast<char*>(x),4);if(x[0]!=s.left||x[1]!=s.right||s.good!=3)throw std::runtime_error("PCM changed");}
 auto received=stream.received;b.generation++;try{stream.audio(b);throw 1;}catch(const std::runtime_error&){}if(!stream.fault()||stream.received!=received)throw std::runtime_error("generation guard");
 Sink blocked;blocked.capacity=false;digital_audio::Return<Sink> full(blocked,7);b.generation=1;b.epoch=0;b.section_rf_good=false;b.section_fraction=0;
 bool overflow=false;for(int n=0;n<29;n++){b.section_time=300+n;try{full.audio(b);}catch(const std::runtime_error&){overflow=true;break;}}if(!overflow||!full.fault())throw std::runtime_error("capacity guard");
 std::cout<<"PASS DIGITAL_RETURN frames="<<stream.delivered<<" maps="<<stream.mapped<<" peak="<<stream.peak<<" unsupported="<<stream.unsupported<<"\n";
}
