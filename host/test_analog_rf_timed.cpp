#include <array>
#include <cassert>
#include <fstream>
#include <iostream>
#include <vector>
#include "../hps/analog_timed_block.hpp"
#include "../hps/linux/analog_dma_core.h"
struct Fake{an_u32 r[20]{};};
static an_u32 rd(void*p,unsigned n){return static_cast<Fake*>(p)->r[n];}
static void wr(void*p,unsigned n,an_u32 v){auto&f=*static_cast<Fake*>(p);if(n==1){if(v==1){f.r[9]=f.r[3];f.r[10]=f.r[4];f.r[1]=3;f.r[12]=1;}else f.r[1]&=~2u;}else f.r[n]=v;}
static std::vector<unsigned char> read(const std::string&name){std::ifstream f(name,std::ios::binary);assert(f);return {std::istreambuf_iterator<char>(f),{}};}
int main(int argc,char**argv){assert(argc==2);unsigned session=0,total=0,blocks=0;
 for(const char*name:{"real","tail1","tail4","short5","stopped"}){
  session++;std::string prefix=std::string(argv[1])+"/"+name;
  auto gold=read(prefix+"-common.bin"),wire=read(prefix+"-output.bin"),timing=read(prefix+"-events.bin");
  assert(wire.size()%16384==0&&timing.size()==3*56);
  constexpr uint64_t origin=0x1000260d960;uint64_t epoch=0x10000000000ULL+session;
  analog_timed::Reader reader;assert(reader.begin(session,epoch,origin));
  Fake f;an_core c{};c.ctx=&f;c.rd=rd;c.wr=wr;f.r[0]=0x31545341;f.r[15]=0x10001;f.r[7]=16384;f.r[8]=64;f.r[1]=4;
  assert(an_start_format(&c,0x100000,session,epoch,origin,0x31485341)==0&&an_ready(&c)==0);
  unsigned samples=0,events=0;
  for(size_t at=0;at<wire.size();at+=16384){
   f.r[5]++;assert(an_available(&c)==1);int last=an_header(&c,wire.data()+at);assert(last>=0);
   assert(reader.accept(wire.data()+at,16384,[&](const unsigned char*p,size_t n){
    for(size_t k=0;k<n;k++){assert(samples*4+4<=gold.size());for(unsigned j=0;j<4;j++)assert(p[k*4+j]==gold[samples*4+j]);samples++;}
   },[&](const audio_timing::Event&e){
    assert(events<3);auto p=timing.data()+events*56;
    assert(e.epoch==epoch&&e.sequence==events&&e.cycles==analog_wire::get(p+16,8)&&e.flags==analog_wire::get(p+24,8)&&e.edge_rf==analog_wire::get(p+32,8)&&e.field_rf==analog_wire::get(p+40,8)&&e.display_rf==analog_wire::get(p+48,8));
    if(events==0)assert(e.flags==((231u<<8)|59)&&e.field_rf==origin);
    else assert(e.flags==(events==1?4u:68u)&&e.display_rf==origin+(events==1?0:256));events++;
   }));assert(an_commit(&c,last)==0);blocks++;
  }
  assert(reader.ended&&samples*4==gold.size()&&events==3&&an_available(&c)==0);total+=samples;
  std::cout<<"PASS RF_TIMED_READER "<<name<<" samples="<<samples<<" events="<<events<<"\n";
 }
 assert(total==61001&&blocks==19);std::cout<<"PASS RF_TIMED_READER samples=61001 events=15 blocks=19\n";
}
