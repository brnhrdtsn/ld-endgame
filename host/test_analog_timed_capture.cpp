#include <array>
#include <cassert>
#include <fstream>
#include <iostream>
#include <vector>
#include "../hps/analog_timed_block.hpp"
#include "../hps/linux/analog_dma_core.h"
struct Fake {an_u32 r[20]{};};
static an_u32 rd(void*p,unsigned n){return static_cast<Fake*>(p)->r[n];}
static void wr(void*p,unsigned n,an_u32 v){auto&f=*static_cast<Fake*>(p);if(n==1){if(v==1){f.r[9]=f.r[3];f.r[10]=f.r[4];f.r[1]=3;f.r[12]=1;}else f.r[1]&=~2u;}else f.r[n]=v;}
int main(int argc,char**argv){assert(argc==2);unsigned all_samples=0,all_events=0;
 for(unsigned run=1;run<=3;run++){
  std::string dir=std::string(argv[1])+"/run"+std::to_string(run);
  std::ifstream input(dir+"/output.bin",std::ios::binary),timing(dir+"/events.bin",std::ios::binary);assert(input&&timing);
  std::vector<unsigned char> expected{std::istreambuf_iterator<char>(timing),{}};assert(expected.size()==29*56);
  Fake f;an_core c{};c.ctx=&f;c.rd=rd;c.wr=wr;f.r[0]=0x31545341;f.r[15]=0x10001;f.r[7]=16384;f.r[8]=64;f.r[1]=4;
  assert(an_start_format(&c,0x100000,1,7,39900000,0x31485341)==0&&an_ready(&c)==0);
  analog_timed::Reader reader;assert(reader.begin(1,7,39900000));unsigned samples=0,events=0,blocks=0;
  std::array<unsigned char,16384> block{};
  while(input.read(reinterpret_cast<char*>(block.data()),block.size())){
   f.r[5]++;assert(an_available(&c)==1);int last=an_header(&c,block.data());assert(last>=0);
   assert(reader.accept(block.data(),block.size(),[&](const unsigned char*p,size_t count){
    for(size_t i=0;i<count;i++){
     uint32_t v=uint32_t(analog_wire::get(p+i*4,4));assert(analog_wire::signed_sample(v)==int(samples%20000)-10000);assert(bool(v&65536)==bool(samples%3));samples++;
    }
   },[&](const audio_timing::Event&e){
    assert(events<29);const auto*p=expected.data()+events*56;
    assert(e.epoch==analog_wire::get(p,8)&&e.sequence==analog_wire::get(p+8,8)&&e.cycles==analog_wire::get(p+16,8)&&e.flags==analog_wire::get(p+24,8)&&e.edge_rf==analog_wire::get(p+32,8)&&e.field_rf==analog_wire::get(p+40,8)&&e.display_rf==analog_wire::get(p+48,8));events++;
   }));
   assert(an_commit(&c,last)==0);blocks++;
  }
  assert(input.eof()&&input.gcount()==0&&blocks==4&&samples==12000&&events==29&&reader.ended&&an_available(&c)==0);
  std::cout<<"PASS CAPTURE_READER run="<<run<<" samples="<<samples<<" events="<<events<<" blocks="<<blocks<<"\n";all_samples+=samples;all_events+=events;
 }
 assert(all_samples==36000&&all_events==87);std::cout<<"PASS CAPTURE_READER totals samples=36000 events=87 blocks=12\n";
}
