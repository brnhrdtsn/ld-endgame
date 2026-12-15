// Explicit audio-first native-rate listening test. Input is decoded PCM+quality.
#include "audio_return_device.hpp"
#include <fstream>
#include <vector>
#include <iostream>
#include <cstring>
int main(int argc,char**argv){try{
 if(argc!=5||std::strcmp(argv[1],"--play"))throw std::runtime_error("usage: audio-first-play --play epoch pcm quality");
 uint64_t epoch=std::stoull(argv[2]);if(!epoch)throw std::runtime_error("epoch");
 std::ifstream pf(argv[3],std::ios::binary|std::ios::ate),qf(argv[4],std::ios::binary|std::ios::ate);auto bytes=pf.tellg();
 if(!pf||!qf||bytes<=0||bytes>441000*4||bytes%4||qf.tellg()!=bytes/2)throw std::runtime_error("bounded PCM/quality extent");
 std::vector<int16_t> pcm(size_t(bytes)/2);std::vector<uint8_t> quality(size_t(bytes)/2);pf.seekg(0);qf.seekg(0);pf.read(reinterpret_cast<char*>(pcm.data()),bytes);qf.read(reinterpret_cast<char*>(quality.data()),bytes/2);
 if(!pf||!qf)throw std::runtime_error("read");for(auto q:quality)if(q>3)throw std::runtime_error("quality flags");
 AudioReturnDevice io;audio_return::Writer<AudioReturnDevice> writer(io);audio_stream::ReturnFormat format;format.source=audio_stream::Source::digital_pcm;format.rate=44100;
 writer.begin(epoch,0,format,true);bool audible=false;uint64_t frames=pcm.size()/2;
 for(uint64_t first=0;first<frames;){unsigned n=unsigned(std::min<uint64_t>(256,frames-first));std::array<audio_return::Sample,256> packet{};
  for(unsigned k=0;k<n;k++){auto i=2*(first+k);packet[k]={pcm[i],pcm[i+1],uint8_t((!(quality[i]&1))|((!(quality[i+1]&1))<<1))};}
  writer.pcm(epoch,first,packet.data(),n);first+=n;if(!audible){writer.mute(false);audible=true;}
 }
 // Once all packets are accepted, cover the bounded queue+mailbox+delivery tail.
 for(int k=0;k<15;k++){usleep(10000);writer.check();}
 writer.mute();writer.stop();std::cout<<"PASS AUDIO_FIRST_PCM frames="<<frames<<" rate=44100 epoch="<<epoch<<"\n";return 0;
 }catch(const std::exception&e){std::cerr<<e.what()<<"\n";return 1;}}
