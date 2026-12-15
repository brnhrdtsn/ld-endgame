// Bounded ESH1 diagnostic capture. No PCM output and no persistent board writes.
#include "../hps/analog_timed_block.hpp"
#include "../hps/linux/analog_dma_uapi.h"
#include <array>
#include <chrono>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <cerrno>
#include <fcntl.h>
#include <sys/ioctl.h>
#include <unistd.h>
using Clock=std::chrono::steady_clock;
static analog_dma_status status(int fd){analog_dma_status s{};if(ioctl(fd,ANALOG_DMA_STATUS,&s))throw std::runtime_error("status");return s;}
int main(int argc,char**argv){int fd=-1;try{
 if(argc!=7 && argc!=8)throw std::runtime_error("usage: efm-timed-capture session epoch rf_origin ready_file records_file timing_file [mirror_file]");
 analog_dma_start start{std::stoull(argv[1]),std::stoull(argv[2]),std::stoull(argv[3])};
 if(!start.session||!start.epoch)throw std::runtime_error("nonzero session/epoch required");
 std::ofstream records(argv[5],std::ios::binary),events(argv[6],std::ios::binary);if(!records||!events)throw std::runtime_error("output files");
 std::ofstream mirror;if(argc==8){mirror.open(argv[7],std::ios::binary);if(!mirror)throw std::runtime_error("mirror file");}
 fd=open("/dev/endgame-analog-dma",O_RDWR|O_CLOEXEC|O_NOFOLLOW);if(fd<0)throw std::runtime_error("open DMA");
 uint32_t format=0;if(ioctl(fd,ANALOG_DMA_FORMAT,&format)||format!=efm_timed::magic)throw std::runtime_error("ESH1 endpoint required");
 auto before=status(fd);if(!(before.status&4)||(before.status&264)||start.session<=before.session)throw std::runtime_error("requires quiescent endpoint and new session");
 efm_timed::Reader reader;if(!reader.begin(start.session,start.epoch,start.rf_origin))throw std::runtime_error("reader begin");
 if(ioctl(fd,AUDIO_DMA_START_EFM,&start))throw std::runtime_error("start EFM");
 auto deadline=Clock::now()+std::chrono::seconds(30);
 while(ioctl(fd,ANALOG_DMA_READY)){if(errno!=EAGAIN||Clock::now()>deadline)throw std::runtime_error("ready timeout");usleep(100);}
 {std::ofstream ready(argv[4]);ready<<"READY\n";if(!ready)throw std::runtime_error("ready file");}
 uint64_t count=0,timing=0,blocks=0,peak=0;std::array<unsigned char,16384> data{};
 while(!reader.ended){
  auto s=status(fd);if((s.status&264)||s.session!=start.session||s.produced<s.consumed||s.produced-s.consumed>64)throw std::runtime_error("DMA fault");
  peak=std::max<uint64_t>(peak,s.produced-s.consumed);
  if(Clock::now()>deadline)throw std::runtime_error("capture timeout");
  auto n=read(fd,data.data(),data.size());if(n<0&&errno==EAGAIN){usleep(20);continue;}
  if(n!=16384||++blocks>4096)throw std::runtime_error("short/oversize capture");
  if(!reader.accept(data.data(),data.size(),[&](const unsigned char*p,size_t n){records.write(reinterpret_cast<const char*>(p),16*n);if(argc==8)mirror.write(reinterpret_cast<const char*>(p),16*n);count+=n;},[&](const audio_timing::Event&e){
   const uint64_t words[]={e.epoch,e.sequence,e.cycles,e.flags,e.edge_rf,e.field_rf,e.display_rf};
   for(auto w:words)for(unsigned i=0;i<8;i++)events.put(char(w>>(8*i)));timing++;
  }))throw std::runtime_error("ESH1 validation");
 }
 records.flush();events.flush();if(argc==8){mirror.flush();if(!mirror)throw std::runtime_error("mirror write");}if(!records||!events)throw std::runtime_error("capture write");
 auto final=status(fd);if(final.produced!=blocks||final.consumed!=blocks||final.status&264||!count)throw std::runtime_error("incomplete capture");
 if(ioctl(fd,ANALOG_DMA_STOP))throw std::runtime_error("stop");
 while(!(status(fd).status&4)){if(Clock::now()>deadline)throw std::runtime_error("stop timeout");usleep(100);}
 close(fd);fd=-1;std::cout<<"{\"status\":\"CAPTURE_PASS\",\"records\":"<<count<<",\"timing\":"<<timing<<",\"blocks\":"<<blocks<<",\"ring_peak\":"<<peak<<"}\n";return 0;
 }catch(const std::exception&e){if(fd>=0){ioctl(fd,ANALOG_DMA_STOP);close(fd);}std::cerr<<e.what()<<"\n";return 1;}}
