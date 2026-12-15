#include "../hps/audio_timing_events.hpp"
#include <fstream>
#include <string>
#include <cassert>
#include <iostream>
using Bytes=std::array<unsigned char,56>;
void put(Bytes&b,int i,uint64_t v){for(int j=0;j<8;j++)b[8*i+j]=uint8_t(v>>(8*j));}
int main(int argc,char**argv){assert(argc==2);std::ifstream f(argv[1]);assert(f);std::string s;audio_timing::Reader reader;uint64_t epoch=0;unsigned stamps=0,video=0;
 while(f>>s){assert(s.size()==112);Bytes b{};for(int i=0;i<7;i++)put(b,i,std::stoull(s.substr(112-16*(i+1),16),nullptr,16));auto e=std::stoull(s.substr(96,16),nullptr,16);if(e!=epoch){assert(reader.begin(e));epoch=e;}audio_timing::Event out{};assert(reader.accept(b.data(),56,out));if(out.startup()){assert(out.display_rf==100&&(out.flags&0x10000));stamps++;}else video++;}
 assert(f.eof()&&stamps==2&&video>10);
 auto record=[](uint64_t flags,uint64_t sub,uint64_t ack){Bytes b{};put(b,0,7);put(b,2,30);put(b,3,flags);put(b,4,sub);put(b,5,ack);put(b,6,UINT64_C(0x100000002));return b;};
 for(auto b:{record(0x81,10,20),record(0x40080,10,20),record(0x80,21,20),record(0x80,10,31)}){audio_timing::Reader x;assert(x.begin(7));audio_timing::Event out{};out.epoch=55;assert(!x.accept(b.data(),56,out)&&x.fault()&&out.epoch==55);}
 for(uint64_t flags:{0x80,0x10080,0x20080,0x30080}){audio_timing::Reader x;assert(x.begin(7));auto b=record(flags,10,20);audio_timing::Event out{};assert(x.accept(b.data(),56,out)&&out.startup()&&out.display_rf==UINT64_C(0x100000002));put(b,1,1);put(b,2,31);assert(!x.accept(b.data(),56,out));assert(x.begin(8));put(b,0,8);put(b,1,0);assert(x.accept(b.data(),56,out));}
 std::cout<<"PASS AUDIO_PROBE_READER stamps="<<stamps<<" video="<<video<<" malformed/duplicate/epoch/high-frame\n";
}
