#define ENDGAME_ANALOG_LIBRARY
#include "hps_analog_bench.cpp"
#include "../hps/analog_timed_batch.hpp"
#include "../hps/analog_audio_timeline.hpp"
struct Gold {unsigned l,r,g,e;};
int main(int argc,char**argv){try{
 if(argc!=4&&argc!=5)return 2;std::string root=argv[1];Config config(argv[2]);audio_tbc::Coefficients table{};std::ifstream coeff(argv[3]);for(auto&p:table)for(auto&o:p)for(auto&v:o)if(!(coeff>>v))return 3;
 std::ifstream cases(root+"/cases.txt");std::string name;uint64_t origin,blocks,samples,frames,events,corrected,total=0;
 while(cases>>name>>origin>>blocks>>samples>>frames>>events>>corrected){
  std::ifstream ng(root+"/"+name+"/nominal.txt"),cg(root+"/"+name+"/expected.txt"),input(root+"/"+name+"/stream.bin",std::ios::binary);
  std::vector<Gold> nominal,gold;Gold v{};while(ng>>v.l>>v.r>>v.g)nominal.push_back(v);while(cg>>v.l>>v.r>>v.g>>v.e)gold.push_back(v);
  Pipeline decoder(config,false,-1);analog_timeline::Timeline timeline(table);timeline.begin(7,origin);analog_timed::Reader reader;if(!reader.begin(1,7,origin))return 4;
  std::ofstream mapping_trace;if(argc==5)mapping_trace.open(std::string(argv[4])+"/"+name+".maps");
  uint64_t next_map=0;
  uint64_t nf=0,of=0,ev=0,nb=0;std::vector<uint32_t> words;words.reserve(4096);
  auto output=[&](){analog_timeline::Output o;while(timeline.produce(o)){if(of>=gold.size())throw std::runtime_error("extra output");const auto& g=gold[of];if(o.frame!=of||o.epoch!=7||uint16_t(o.pcm.left)!=g.l||uint16_t(o.pcm.right)!=g.r||o.pcm.good!=g.g||o.estimated!=bool(g.e))throw std::runtime_error("corrected mismatch "+name+" "+std::to_string(of));of++;}};
  auto audio=[&](const unsigned char*p,size_t n){words.resize(n);for(size_t i=0;i<n;i++)words[i]=uint32_t(analog_wire::get(p+i*4,4));decoder.block_common(words.data(),n,nullptr,false);
   for(size_t i=0;i<decoder.l.size();i++){auto l=decoder.l[i],r=decoder.r[i];audio_tbc::PCM value{int16_t(quant(l.v,16)),int16_t(quant(r.v,16)),uint8_t(l.good|r.good<<1)};
    if(nf>=nominal.size())throw std::runtime_error("extra PCM");auto g=nominal[nf];if(uint16_t(value.left)!=g.l||uint16_t(value.right)!=g.r||value.good!=g.g)throw std::runtime_error("nominal mismatch");
    if(!timeline.pcm(7,nf++,value))throw std::runtime_error("PCM input");output();
   }};
  auto timing=[&](const audio_timing::Event&e){analog_timeline::Display d;if(!timeline.timing(e,d))throw std::runtime_error("timing input");
   while(next_map<timeline.mapping_count()){
    analog_timeline::Mapping m;if(!timeline.mapping_at(next_map,m)||m.field!=next_map||m.epoch!=7)throw std::runtime_error("map publication lost");next_map++;
    if(argc==5)mapping_trace<<"1 "<<std::hex<<m.epoch<<" "<<m.rf<<" "<<m.field<<" "<<m.frame<<" 0 0 0\n";
   }
   if(argc==5&&(e.flags&4))mapping_trace<<"2 "<<std::hex<<e.epoch<<" "<<e.display_rf<<" "<<d.field<<" "<<d.frame<<" "<<bool(e.flags&64)<<" "<<d.good<<" 0\n";
   ev++;output();};
  std::array<unsigned char,16384> packet{},first{};
  while(input.read(reinterpret_cast<char*>(packet.data()),packet.size())){if(!nb)first=packet;if(!analog_timed::accept_batched(reader,packet.data(),packet.size(),audio,timing))throw std::runtime_error("packet rejected");nb++;}
  if(argc==5&&!mapping_trace)throw std::runtime_error("map trace write");
  if(!input.eof()||!reader.ended||reader.index!=samples||nb!=blocks||nf!=frames||of!=corrected||ev!=events||timeline.fault()||timeline.expired)throw std::runtime_error("end counts "+name);
  // Malformed packets must invoke no decoding callbacks, even if corruption is late.
  for(size_t byte:{size_t(0),size_t(4),size_t(8),size_t(16),size_t(24),size_t(32),size_t(40),size_t(48),size_t(52),size_t(56),size_t(60),size_t(64),size_t(66),size_t(68),size_t(75),size_t(16383)}){
   auto bad=first;bad[byte]^=128;analog_timed::Reader reject;reject.begin(1,7,origin);unsigned calls=0;
   if(reject.accept(bad.data(),bad.size(),[&](const unsigned char*,size_t){calls++;},[&](const audio_timing::Event&){calls++;})||calls||!reject.failed)throw std::runtime_error("malformed packet atomicity");
  }
  std::cout<<"PASS "<<name<<" blocks="<<nb<<" nominal="<<nf<<" corrected="<<of<<" timing="<<ev<<"\n";total+=of;
 }
 // Timing-only tail is legal after RF_END; STREAM_END ends ownership publication.
 std::array<unsigned char,16384> tail{};auto put=[&](size_t at,uint64_t v,int n){analog_wire::put(tail.data()+at,v,n);};
 put(0,analog_timed::magic,4);put(4,1,2);put(6,3,2);put(8,1,8);put(24,7,8);put(48,80,4);put(52,analog_timed::format,4);put(56,3,4);
 put(64,3,2);put(72,2,2);put(76,56,4);put(80,7,8);put(96,1,8);put(104,4,8);put(128,123,8);put(136,4,2);
 analog_timed::Reader tail_reader;tail_reader.begin(1,7,0);unsigned tail_events=0;
 if(!tail_reader.accept(tail.data(),tail.size(),[](const unsigned char*,size_t){throw std::runtime_error("tail audio");},[&](const audio_timing::Event&e){if(e.display_rf!=123)throw std::runtime_error("tail provenance");tail_events++;})||!tail_reader.ended||!tail_reader.rf_ended||tail_events!=1)throw std::runtime_error("timing tail");
 if(tail_reader.accept(tail.data(),tail.size(),[](const unsigned char*,size_t){},[](const audio_timing::Event&){}))throw std::runtime_error("after end accepted");
 put(136,3,2);analog_timed::Reader duplicate_end;duplicate_end.begin(1,7,0);unsigned calls=0;
 if(duplicate_end.accept(tail.data(),tail.size(),[&](const unsigned char*,size_t){calls++;},[&](const audio_timing::Event&){calls++;})||calls)throw std::runtime_error("duplicate RF end");
 if(total!=5155)return 5;std::cout<<"PASS ANALOG_TIMED_BLOCKS corrected="<<total<<" malformed=48\n";
 }catch(const std::exception&e){std::cerr<<e.what()<<"\n";return 1;}}
