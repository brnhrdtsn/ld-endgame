#include "analog_tbc_check.hpp"
#include <iostream>
struct Record {int32_t l,r;uint32_t good;int16_t left,right;};
int main(int argc,char**argv){try{if(argc!=3)return 2;AnalogTbcCheck check(argv[1]);std::ifstream f(argv[2],std::ios::binary);Record r;
 while(f.read(reinterpret_cast<char*>(&r),sizeof r))check.push(r.left,r.right,uint8_t(r.good));
 if(!f.eof())return 3;check.finish();std::cout<<"PASS streaming_tbc frames="<<check.corrected<<" checksum="<<check.checksum<<"\n";
 }catch(const std::exception&e){std::cerr<<e.what()<<"\n";return 1;}}
