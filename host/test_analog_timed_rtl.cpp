#include <cassert>
#include <array>
#include <fstream>
#include <iostream>
#include "../hps/analog_timed_block.hpp"
#include "../hps/linux/analog_dma_core.h"
struct Fake {an_u32 r[20]{};};
an_u32 rd(void*p,unsigned n){return static_cast<Fake*>(p)->r[n];}
void wr(void*p,unsigned n,an_u32 v){auto&f=*static_cast<Fake*>(p);if(n==1){if(v==1){f.r[9]=f.r[3];f.r[10]=f.r[4];f.r[1]=3;f.r[12]=1;}else f.r[1]&=~2u;}else f.r[n]=v;}
int main(int argc,char**argv){assert(argc==2);unsigned total=0;
 for(unsigned n:{1u,2u,31u,32u,33u,3840u}){
  std::ifstream in(std::string(argv[1])+"/directed"+std::to_string(n)+".bin",std::ios::binary);assert(in);
  std::array<unsigned char,16384> p{};analog_timed::Reader reader;Fake f;an_core c{};c.ctx=&f;c.rd=rd;c.wr=wr;
  f.r[0]=0x31545341;f.r[15]=0x10001;f.r[7]=16384;f.r[8]=64;f.r[1]=4;
  assert(an_start_format(&c,0x100000,1,7,81900000,0x31485341)==0&&an_ready(&c)==0);
  assert(reader.begin(1,7,81900000));unsigned sample=0,events=0,blocks=0;bool saw_rf_tail=false;
  while(in.read(reinterpret_cast<char*>(p.data()),p.size())){
   f.r[5]++;int last=an_header(&c,p.data());assert(last>=0);
   assert(reader.accept(p.data(),p.size(),[&](const unsigned char*d,size_t count){for(size_t k=0;k<count;k++){
    auto w=uint32_t(analog_wire::get(d+4*k,4));assert(analog_wire::signed_sample(w)==int(sample%20000)-10000);assert(bool(w&65536)==bool(sample%3));sample++;
   }},[&](const audio_timing::Event&e){assert(saw_rf_tail&&e.display_rf==1234&&e.flags==4);events++;}));
   assert(an_commit(&c,last)==0);if(reader.rf_ended&&!reader.ended){saw_rf_tail=true;f.r[14]=3;f.r[1]=4;assert(an_available(&c)==-EAGAIN);f.r[1]=3;}
   blocks++;
  }
  assert(reader.ended&&sample==n&&events==1&&an_available(&c)==0);total+=blocks;
 }
 std::cout<<"PASS RTL partial/full/tail reader+driver cases=6 blocks="<<total<<"\n";
}
