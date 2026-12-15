#include "../hps/analog_timed_block.hpp"
#include "../hps/linux/analog_dma_core.h"
#include <cassert>
#include <fstream>
#include <vector>
#include <iostream>
#include <string>
struct Fake {an_u32 r[22]{};};
an_u32 rd(void*p,unsigned n){return static_cast<Fake*>(p)->r[n];}
void wr(void*p,unsigned n,an_u32 v){auto&f=*static_cast<Fake*>(p);if(n==1){if(v==1){f.r[9]=f.r[3];f.r[10]=f.r[4];f.r[1]=3;f.r[12]=1;f.r[15]=(f.r[20]&1)?0x10002:0x10001;}else f.r[1]&=~2u;}else f.r[n]=v;}
std::vector<unsigned char> words(const std::string& path,unsigned width){
 std::ifstream f(path);assert(f);std::vector<unsigned char>b;std::string s;
 while(f>>s){assert(s.size()==width*2);for(unsigned k=0;k<width;k++)b.push_back(static_cast<unsigned char>(std::stoul(s.substr(s.size()-2-2*k,2),nullptr,16)));}return b;
}
int main(int argc,char**argv){assert(argc==2||argc==3);bool probe=argc==3;std::string dir=argv[1];unsigned total=0,total_events=0,blocks=0;
 for(const auto* name:{"digital","analog","digital_tail","analog_tail","analog_short"}){
  bool digital=std::string(name).find("digital")==0;
  auto data=words(dir+"/"+name+"-output.hex",8),expected=words(dir+"/"+name+"-reference.hex",digital?8:4),events=words(dir+"/"+name+"-events.hex",56);
  assert(!data.empty()&&data.size()%16384==0&&expected.size()%(digital?16:4)==0);
  const auto session=an_le(data.data()+8,8),epoch=an_le(data.data()+24,8),origin=an_le(data.data()+40,8);
  Fake f;an_core core{};core.ctx=&f;core.rd=rd;core.wr=wr;
  f.r[0]=0x31545355;f.r[15]=0x10002;f.r[21]=0x10003;f.r[7]=16384;f.r[8]=64;f.r[1]=4;
  assert(an_start_format(&core,0x10000000,session,epoch,origin,digital?0x31485345:0x31485341)==0&&an_ready(&core)==0);
  auto check=[&]<typename Reader>(){Reader reader;assert(reader.begin(session,epoch,origin));std::vector<unsigned char> got;unsigned event=0,stamps=0;
  for(size_t at=0;at<data.size();at+=16384){
   f.r[5]++;assert(an_available(&core)==1);int last=an_header(&core,data.data()+at);assert(last>=0);
   assert(reader.accept(data.data()+at,16384,[&](const unsigned char*p,size_t n){got.insert(got.end(),p,p+(digital?16:4)*n);},[&](const audio_timing::Event&e){
    if(e.startup()){stamps++;assert(e.display_rf==0x100000002ULL&&e.flags==0x10080);}
    assert(event*56<events.size());const auto*p=events.data()+event*56;
    assert(e.epoch==an_le(p,8)&&e.sequence==an_le(p+8,8)&&e.cycles==an_le(p+16,8)&&e.flags==an_le(p+24,8)&&e.edge_rf==an_le(p+32,8)&&e.field_rf==an_le(p+40,8)&&e.display_rf==an_le(p+48,8));event++;
   }));assert(an_commit(&core,last)==0);blocks++;
  }
  assert(stamps==(probe?1u:0u));
  assert(reader.ended&&core.ended&&an_available(&core)==0&&got==expected&&event*56==events.size());total+=unsigned(got.size()/(digital?16:4));total_events+=event;
  std::cout<<"PASS SELECTED_AXI "<<name<<" records="<<got.size()/(digital?16:4)<<" timing="<<event<<"\n";
  };
  if(digital)check.template operator()<efm_timed::Reader>();else check.template operator()<analog_timed::Reader>();
 }
 std::cout<<"PASS SELECTED_AXI total_records="<<total<<" timing="<<total_events<<" blocks="<<blocks<<"\n";
}
