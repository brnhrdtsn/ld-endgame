#include "../hps/audio_timing_events.hpp"
#include <fstream>
#include <iostream>
#include <string>
#include <vector>
#include <stdexcept>
using Bytes=std::array<unsigned char,56>;
static void put(Bytes& b,size_t w,uint64_t v){for(size_t j=0;j<8;j++)b[w*8+j]=uint8_t(v>>(8*j));}
int main(int argc,char**argv){try{
 if(argc!=2)return 2;std::ifstream f(argv[1]);std::string line;std::vector<Bytes> records;
 audio_timing::Reader reader;uint64_t epoch=0;size_t checked=0;
 while(f>>line){if(line.size()!=112)throw std::runtime_error("hex size");Bytes b{};for(size_t i=0;i<7;i++)put(b,i,std::stoull(line.substr(112-16*(i+1),16),nullptr,16));
  uint64_t e=std::stoull(line.substr(96,16),nullptr,16);if(e!=epoch){if(!reader.begin(e))throw std::runtime_error("begin");epoch=e;}
  audio_timing::Event event{};if(!reader.accept(b.data(),b.size(),event))throw std::runtime_error("RTL parse");records.push_back(b);checked++;
 }
 if(!f.eof()||checked!=1765)throw std::runtime_error("record count");
 auto reject=[&](Bytes b,size_t size){audio_timing::Reader x;x.begin(0x100000001ULL);audio_timing::Event out{};out.epoch=123;
  if(x.accept(b.data(),size,out)||!x.fault()||out.epoch!=123)throw std::runtime_error("negative atomicity");};
 Bytes b=records[0];reject(b,55);put(b,0,0);reject(b,56);b=records[0];put(b,1,1);reject(b,56);
 b=records[0];put(b,2,UINT64_MAX);reject(b,56);b=records[0];put(b,3,1ULL<<63);reject(b,56);
 b=records[0];put(b,3,0);reject(b,56);b=records[0];put(b,3,2);reject(b,56); // absent edge has stale payload
 b=records[0];put(b,5,1);reject(b,56);b=records[0];put(b,6,1);reject(b,56);
 audio_timing::Reader x;x.begin(0x100000001ULL);audio_timing::Event out{};
 if(!x.accept(records[0].data(),56,out)||x.accept(records[0].data(),56,out)||!x.fault())throw std::runtime_error("duplicate");
 if(x.begin(0x100000001ULL)||!x.begin(0x100000002ULL))throw std::runtime_error("epoch policy");
 x.transport_fault();if(x.accept(records[0].data(),56,out))throw std::runtime_error("transport quarantine");
 audio_timing::Reader y;y.begin(0x100000001ULL);if(!y.accept(records[0].data(),56,out))return 3;
 b=records[1];for(size_t j=0;j<8;j++)b[16+j]=records[0][16+j];if(y.accept(b.data(),56,out))throw std::runtime_error("cycle reversal");
 std::cout<<"PASS AUDIO_TIMING_READER records="<<checked<<" malformed/sequence/epoch/cycle/transport\n";return 0;
 }catch(const std::exception&e){std::cerr<<e.what()<<"\n";return 1;}}
