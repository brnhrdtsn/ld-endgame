#include "analog_block.hpp"
#include <cassert>
#include <iostream>
using namespace analog_wire;
int main(){
 std::array<uint32_t,samples> data{};for(size_t i=0;i<samples;i++)data[i]=65536|uint16_t(int(i)-2040);
 std::array<uint8_t,bytes> good{},bad{};std::vector<uint32_t> out;uint64_t checks=0;
 auto start=[] {Reader r;r.begin(1,7,39900000);return r;};
 encode(good.data(),data.data(),samples,1,7,39900000,0,0,false);
 {auto r=start();assert(r.accept(good.data(),bytes,out)&&out.size()==samples);assert(std::equal(out.begin(),out.end(),data.begin()));checks++;}
 // Every truncation and every reserved/identity/header bit is rejected atomically.
 for(size_t n=0;n<bytes;n++){auto r=start();out={123};assert(!r.accept(good.data(),n,out)&&r.fault&&out==std::vector<uint32_t>{123});checks++;}
 for(int byte=0;byte<64;byte++)for(int bit=0;bit<8;bit++){
  // LAST may legally be asserted on a full block; all other single-bit changes fail.
  if(byte==6&&bit==1)continue;
  bad=good;bad[byte]^=uint8_t(1<<bit);auto r=start();out={123};assert(!r.accept(bad.data(),bytes,out)&&r.fault&&out[0]==123);checks++;
 }
 for(uint32_t v:{uint32_t(27154),uint32_t(uint16_t(-27154)),uint32_t(1<<17),uint32_t(1u<<31)}){bad=good;put(bad.data()+header+4*(samples-1),v,4);auto r=start();out={123};assert(!r.accept(bad.data(),bytes,out)&&out[0]==123);checks++;}
 for(int v:{-27153,27153,0}){bad=good;put(bad.data()+header,uint16_t(v)|65536,4);auto r=start();assert(r.accept(bad.data(),bytes,out)&&signed_sample(out[0])==v);checks++;}
 {auto r=start();assert(r.accept(good.data(),bytes,out));assert(!r.accept(good.data(),bytes,out)&&r.fault);assert(!r.accept(good.data(),bytes,out));r.quiesced();bool rejected=false;try{r.begin(1,7,39900000);}catch(...){rejected=true;}assert(rejected);r.begin(2,8,10);encode(bad.data(),data.data(),3,2,8,10,0,0,true);assert(r.accept(bad.data(),bytes,out)&&r.ended&&out.size()==3);assert(!r.accept(bad.data(),bytes,out));checks++;}
 {auto r=start();assert(r.accept(good.data(),bytes,out));encode(bad.data(),data.data(),5,1,7,39900000,1,samples,true);assert(r.accept(bad.data(),bytes,out)&&r.index==samples+5);checks++;}
 {encode(bad.data(),data.data(),3,1,7,39900000,0,0,true);bad.back()=1;auto r=start();assert(!r.accept(bad.data(),bytes,out));checks++;}
 {Reader r;r.begin(1ULL<<40,1ULL<<44,1ULL<<48);encode(bad.data(),data.data(),samples,1ULL<<40,1ULL<<44,1ULL<<48,0,0,true);assert(r.accept(bad.data(),bytes,out));checks++;}
 {Reader r;r.begin(1,1,UINT64_MAX-4);encode(bad.data(),data.data(),2,1,1,UINT64_MAX-4,0,0,true);assert(!r.accept(bad.data(),bytes,out));checks++;}
 for(uint64_t frame:{0ULL,1ULL,24ULL,48000ULL,1000000000ULL}){assert(pcm_time_thirds(39900000,frame)==int64_t(119700000+frame*2500)-87903);checks++;}
 assert(pcm_time_thirds(0,0)==-87903);bool overflow=false;try{(void)pcm_time_thirds(UINT64_MAX,UINT64_MAX);}catch(...){overflow=true;}assert(overflow);checks++;
 {Reader r;r.begin(1,1,0);bool rejected=false;try{r.begin(2,1,0);}catch(...){rejected=true;}assert(rejected);checks++;}
 {auto r=start();assert(r.accept(good.data(),bytes,out));encode(bad.data(),data.data(),samples,1,7,39900000,1,samples,false);assert(r.accept(bad.data(),bytes,out,true)&&out.size()==2*samples);encode(bad.data(),data.data(),samples,1,7,39900000,2,2*samples,false);assert(!r.accept(bad.data(),bytes,out,true)&&r.fault&&out.size()==2*samples);checks++;}
 std::cout<<"{\"contract_checks\":"<<checks<<"}\n";
}
