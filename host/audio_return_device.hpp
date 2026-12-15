#pragma once
#include "audio_transfer_profile.hpp"
#include "../hps/audio_return_writer.hpp"
#include <fcntl.h>
#include <unistd.h>
#include <cerrno>
#include <chrono>
class AudioReturnDevice {
 int fd=-1;
 public:
 AudioReturnDevice(){fd=open("/dev/endgame-audio-return",O_RDWR|O_CLOEXEC|O_NOFOLLOW);if(fd<0)throw std::runtime_error("open audio return");}
 ~AudioReturnDevice(){if(fd>=0)close(fd);}
 AudioReturnDevice(const AudioReturnDevice&)=delete;AudioReturnDevice& operator=(const AudioReturnDevice&)=delete;
 uint32_t read(unsigned w){uint32_t v;if(AudioTransferProfile::instance().call(2,[&]{return pread(fd,&v,4,4*w);})!=4)throw std::runtime_error("audio register read");return v;}
 template<class F> void wait(F ready){auto end=std::chrono::steady_clock::now()+std::chrono::seconds(1);while(!ready()){if(std::chrono::steady_clock::now()>end)throw std::runtime_error("audio return timeout");usleep(50);}}
 void packet(uint64_t e,uint64_t first,uint32_t seq,const audio_return::Sample* s,unsigned n){
  if(!n||n>256)throw std::invalid_argument("audio packet size");
  std::array<uint32_t,520> words{uint32_t(e),uint32_t(e>>32),uint32_t(first),uint32_t(first>>32),seq,n,0,0};
  for(unsigned k=0;k<n;k++){words[8+2*k]=uint16_t(s[k].left)|(uint32_t(uint16_t(s[k].right))<<16);words[9+2*k]=s[k].good;}
  wait([&]{auto count=AudioTransferProfile::instance().call(4,[&]{return pwrite(fd,words.data(),32+8*n,88);});if(count==32+8*n)return true;if(count<0&&errno==EAGAIN)return false;throw std::runtime_error("audio batch write");});
 }
 void write(unsigned w,uint32_t v){wait([&]{auto n=AudioTransferProfile::instance().call(3,[&]{return pwrite(fd,&v,4,4*w);});if(n==4)return true;if(n<0&&errno==EAGAIN)return false;throw std::runtime_error("audio register write");});}
};
