#include "../hps/analog_timed_block.hpp"
#include <cassert>
#include <fstream>
#include <iostream>
#include <iterator>
#include <vector>
#include <string>
using Block=std::array<unsigned char,16384>;
int main(int argc,char**argv){
 assert(argc==2);std::string dir=argv[1];
 std::ifstream src(dir+"/records.bin",std::ios::binary);assert(src);
 std::vector<unsigned char> expected((std::istreambuf_iterator<char>(src)),{}),actual;
 std::ifstream input(dir+"/output.hex");assert(input);std::vector<Block> blocks;Block b{};std::string w;size_t at=0;
 while(input>>w){analog_wire::put(b.data()+at,std::stoull(w,nullptr,16),8);at+=8;if(at==b.size()){blocks.push_back(b);at=0;}}
 assert(at==0&&!blocks.empty());efm_timed::Reader reader;assert(reader.begin(1,7,81900000));unsigned events=0;
 bool rf_end=false;
 for(const auto& p:blocks)assert(reader.accept(p.data(),p.size(),[&](const unsigned char*d,size_t n){assert(!rf_end);actual.insert(actual.end(),d,d+16*n);},[&](const audio_timing::Event&e){assert(e.sequence==events&&e.display_rf==1234&&e.flags==4);events++;},[&]{assert(!rf_end&&actual==expected);rf_end=true;}));
 assert(rf_end&&reader.ended&&events==2&&actual==expected&&reader.index==4098);
 auto none=[](auto...){assert(false&&"invalid block delivered callback");};unsigned rejected=0;
 auto bad=[&](Block p){efm_timed::Reader r;assert(r.begin(1,7,81900000));assert(!r.accept(p.data(),p.size(),none,none));assert(r.failed&&r.timing.fault());rejected++;};
 auto first=blocks.front();
 for(size_t offset:{size_t(0),size_t(4),size_t(8),size_t(16),size_t(24),size_t(32),size_t(40),size_t(52),size_t(56),size_t(60)}){auto p=first;p[offset]^=1;bad(p);}
 size_t efm=64;while(analog_wire::get(first.data()+efm,2)!=5){efm+=8+size_t(analog_wire::get(first.data()+efm+4,4));assert(efm<16384);}
 {auto p=first;p[efm]=1;bad(p);} // Analog kind inside digital envelope.
 {auto p=first;p[efm+2]=1;bad(p);} // Reserved bits.
 {auto p=first;p[efm+4]=15;bad(p);} // Partial EFM record.
 {auto p=first;p[efm+8]=0;bad(p);} // Bad EFM version.
 {auto p=first;p[efm+8+16+4]^=1;bad(p);} // Event sequence gap without loss marker.
 {auto p=first;p[16383]=1;bad(p);} // Padding.
 analog_timed::Reader analog;assert(analog.begin(1,7,81900000));assert(!analog.accept(first.data(),first.size(),none,none));
 efm_timed::Reader callback;assert(callback.begin(1,7,81900000));bool threw=false;
 try{callback.accept(first.data(),first.size(),[](auto...){throw std::runtime_error("consumer");},[](auto...){});}catch(const std::runtime_error&){threw=true;}
 assert(threw&&callback.failed&&callback.timing.fault());
 assert(!reader.accept(first.data(),first.size(),none,none));reader.quiesced();assert(!reader.begin(1,8,81900000));assert(!reader.begin(2,7,81900000));assert(reader.begin(2,8,81900000));
 std::cout<<"PASS EFM_TIMED_READER records="<<actual.size()/16<<" events="<<events<<" blocks="<<blocks.size()<<" malformed="<<rejected<<" mode/restart/callback checks\n";
}
