// Bounded physical DMA consumer; no bridge/reset/reconfiguration operations.
#define ENDGAME_ANALOG_LIBRARY
#include "hps_analog_bench.cpp"
#include "../hps/analog_block.hpp"
#include "../hps/linux/analog_dma_uapi.h"
#include <cerrno>
#include <fcntl.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <cstring>
#include <memory>
#include "analog_tbc_check.hpp"
#include "analog_dma_buffer.hpp"
template<class T> static std::vector<T> load_file(const char* path){
 std::ifstream f(path,std::ios::binary|std::ios::ate);auto n=f.tellg();
 if(!f||n<=0||uint64_t(n)>64*1024*1024||n%sizeof(T))throw std::runtime_error("reference size");
 std::vector<T> v(size_t(n)/sizeof(T));f.seekg(0);f.read(reinterpret_cast<char*>(v.data()),n);
 if(!f)throw std::runtime_error("reference read");return v;
}
static analog_dma_status status(int fd){analog_dma_status s{};if(ioctl(fd,ANALOG_DMA_STATUS,&s))throw std::runtime_error("status ioctl");return s;}
int main(int argc,char** argv){int fd=-1;try{
 if(argc!=8&&argc!=9&&argc!=10&&argc!=11&&argc!=13)throw std::runtime_error("usage: consumer coeff common pcm session epoch ready_file decode");
 auto common=load_file<uint32_t>(argv[2]);auto gold=load_file<Record>(argv[3]);
 const unsigned repeats=argc>=9?unsigned(std::stoul(argv[8])):1;
 const unsigned stall_ms=argc>=10?unsigned(std::stoul(argv[9])):0;
 if(!repeats||repeats>40||(stall_ms!=0&&stall_ms!=20)||(repeats>1&&common.size()%2))throw std::runtime_error("repeat/stall bounds");
 const uint64_t period=repeats>1?common.size()/2:common.size(),total=period*repeats;
 auto equal_common=[&](const uint32_t* data,size_t count,uint64_t position){
  if(position+count>total)return false;
  while(count){size_t index=position<period?size_t(position):size_t(period+position%period);
   size_t n=std::min(count,size_t(period-position%period));
   if(memcmp(data,common.data()+index,n*4))return false;
   data+=n;count-=n;position+=n;
  }return true;
 };
 const uint64_t session=std::stoull(argv[4]),epoch=std::stoull(argv[5]),origin=39900000;
 bool decode=std::stoi(argv[7])!=0;
 std::unique_ptr<AnalogTbcCheck> tbc;
 if(argc>=11){if(!decode||repeats!=40)throw std::runtime_error("TBC requires full decoded fixture");tbc=std::make_unique<AnalogTbcCheck>(argv[10]);}
 Config config(argv[1]);pin(2);Pipeline decoder(config,true,3);
 analog_wire::Reader reader;reader.begin(session,epoch,origin);
 fd=open("/dev/endgame-analog-dma",O_RDWR|O_CLOEXEC|O_NOFOLLOW);if(fd<0)throw std::runtime_error("open");
 const bool recover=argc==13&&std::string(argv[11])=="recover-full";
 const bool buffered=argc==13&&std::string(argv[12])=="buffered";
 if(argc==13&&((std::string(argv[11])!="normal"&&!recover)||(std::string(argv[12])!="direct"&&!buffered)))throw std::runtime_error("mode");
 auto before=status(fd);
 const bool full_restart=recover&&before.status==28&&before.frontend==0&&before.source==0&&before.produced>=before.consumed&&before.produced-before.consumed==64;
 if(!(before.status&4)||((before.status&264)&&!full_restart)||(before.frontend&2)||session<=before.session)throw std::runtime_error("not quiesced/new session");
 analog_dma_start start{session,epoch,origin};if(ioctl(fd,ANALOG_DMA_START,&start))throw std::runtime_error("start");
 auto deadline=Clock::now()+std::chrono::seconds(10+int(total/8000000)+1);
 while(ioctl(fd,ANALOG_DMA_READY)){if(errno!=EAGAIN||Clock::now()>deadline)throw std::runtime_error("ready");usleep(100);}
 {std::ofstream ready(argv[6]);ready<<"READY\n";if(!ready)throw std::runtime_error("ready file");}
 std::array<uint8_t,16384> block{};std::vector<uint32_t> words;words.reserve(4080);
 uint64_t samples=0,frames=0,blocks=0,peak=0,stalls=0,next_stall=1600000;double max_service=0;auto begin=Clock::now();auto cpu=std::clock();
 uint64_t drain_peak=0;bool pinned=false;
 std::unique_ptr<AnalogDmaBuffer> queue;
 if(buffered)queue=std::make_unique<AnalogDmaBuffer>([&](unsigned char* data){
  if(!pinned){pin(1);pinned=true;}
  auto st=status(fd);if(st.status&264||st.session!=session)throw std::runtime_error("drain transport fault");
  if(st.produced<st.consumed||st.produced-st.consumed>64)throw std::runtime_error("drain counters");
  drain_peak=std::max<uint64_t>(drain_peak,st.produced-st.consumed);
  if(Clock::now()>deadline)throw std::runtime_error("drain timeout");
  ssize_t n=read(fd,data,16384);if(n<0&&errno!=EAGAIN)throw std::runtime_error("drain read fault");return int(n);
 });
 for(;;){
  if(stall_ms&&samples>=next_stall&&samples<total){usleep(stall_ms*1000);stalls++;next_stall+=1600000;}
  if(!queue){auto st=status(fd);if(st.status&264||st.session!=session)throw std::runtime_error("transport fault");
   if(st.produced<st.consumed||st.produced-st.consumed>64)throw std::runtime_error("ring counters");peak=std::max<uint64_t>(peak,st.produced-st.consumed);}
  auto a=Clock::now();const unsigned char* data=queue?queue->next():block.data();
  ssize_t n=queue?(data?16384:0):read(fd,block.data(),block.size());
  if(n<0){if(errno!=EAGAIN||Clock::now()>deadline)throw std::runtime_error("read timeout/fault");usleep(20);continue;}
  if(!n)break;
  if(!reader.accept(data,size_t(n),words)||!equal_common(words.data(),words.size(),samples))throw std::runtime_error("wire/common mismatch");
  if(decode){decoder.block_common(words.data(),words.size(),nullptr,false);
   for(size_t i=0;i<decoder.l.size();i++){
    auto l=decoder.l[i],r=decoder.r[i];Record v{l.v,r.v,uint32_t(l.good)|(uint32_t(r.good)<<1),int16_t(quant(l.v,16)),int16_t(quant(r.v,16))};
    if(frames>=gold.size()||memcmp(&v,&gold[frames],sizeof v))throw std::runtime_error("PCM mismatch");frames++;
    if(tbc)tbc->push(v.l16,v.r16,uint8_t(v.good));
   }
  }
  if(queue)queue->release();
  else {auto after=status(fd);if(after.status&264||after.session!=session)throw std::runtime_error("post-decode fault");}
  samples+=words.size();blocks++;max_service=std::max(max_service,std::chrono::duration<double>(Clock::now()-a).count());
 }
 if(queue){queue->join();peak=drain_peak;}
 if(tbc)tbc->finish();
 auto final=status(fd);
 if((final.status&264)||final.session!=session||!reader.ended||samples!=total||(decode&&frames!=gold.size())||final.produced!=blocks||final.consumed!=blocks)throw std::runtime_error("incomplete");
 if(ioctl(fd,ANALOG_DMA_STOP))throw std::runtime_error("stop");
 for(;;){auto stopped=status(fd);if(stopped.status&264)throw std::runtime_error("stop fault");if(stopped.status&4)break;if(Clock::now()>deadline)throw std::runtime_error("drain timeout");usleep(100);}
 close(fd);fd=-1;
 std::cout<<"{\"status\":\"PASS\",\"session\":"<<session<<",\"samples\":"<<samples<<",\"blocks\":"<<blocks<<",\"frames\":"<<frames<<",\"decode\":"<<(decode?"true":"false")<<",\"tbc_frames\":"<<(tbc?tbc->corrected:0)<<",\"tbc_checksum\":"<<(tbc?tbc->checksum:0)<<",\"buffered\":"<<buffered<<",\"software_high_water\":"<<(queue?queue->high_water:0)<<",\"recovered_full\":"<<full_restart<<",\"ring_high_water\":"<<peak<<",\"stalls\":"<<stalls<<",\"max_service_s\":"<<max_service<<",\"wall_s\":"<<std::chrono::duration<double>(Clock::now()-begin).count()<<",\"cpu_s\":"<<double(std::clock()-cpu)/CLOCKS_PER_SEC<<"}\n";
 return 0;
 }catch(const std::exception& e){if(fd>=0){ioctl(fd,ANALOG_DMA_STOP);close(fd);}std::cerr<<"FAILED: "<<e.what()<<"\n";return 1;}}
