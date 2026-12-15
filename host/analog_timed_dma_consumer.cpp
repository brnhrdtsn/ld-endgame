// Physical ASH1 qualification: exact common/nominal PCM, real timing, no PCM output.
#define ENDGAME_ANALOG_LIBRARY
#include "hps_analog_bench.cpp"
#include "../hps/analog_timed_batch.hpp"
#include "../hps/analog_audio_timeline.hpp"
#include "../hps/linux/analog_dma_uapi.h"
#include "analog_dma_buffer.hpp"
#include <fcntl.h>
#include <sys/ioctl.h>
#include <unistd.h>
#include <cerrno>
#include <cstring>

template<class T> static std::vector<T> load(const char* path){
 std::ifstream f(path,std::ios::binary|std::ios::ate);auto n=f.tellg();
 if(!f||n<=0||uint64_t(n)>64*1024*1024||n%sizeof(T))throw std::runtime_error("reference size");
 std::vector<T> v(size_t(n)/sizeof(T));f.seekg(0);f.read(reinterpret_cast<char*>(v.data()),n);
 if(!f)throw std::runtime_error("reference read");return v;
}
static analog_dma_status status(int fd){analog_dma_status s{};if(ioctl(fd,ANALOG_DMA_STATUS,&s))throw std::runtime_error("status ioctl");return s;}
int main(int argc,char**argv){int fd=-1;try{
 if(argc<10||argc>12)throw std::runtime_error("usage: timed-consumer coeff common pcm session epoch ready repeats stall_ms tbc_coeff");
 auto common=load<uint32_t>(argv[2]);auto gold=load<Record>(argv[3]);
 uint64_t session=std::stoull(argv[4]),epoch=std::stoull(argv[5]),origin=39900000;
 unsigned repeats=unsigned(std::stoul(argv[7])),stall=unsigned(std::stoul(argv[8]));
 if(!session||!epoch||!repeats||repeats>40||(stall!=0&&stall!=20)||(repeats>1&&common.size()%2))throw std::runtime_error("arguments");
 bool recover_request=false,capture_first=false;for(int i=10;i<argc;i++){std::string option=argv[i];if(option=="recover-full")recover_request=true;else if(option=="capture-first")capture_first=true;else throw std::runtime_error("mode");}
 uint64_t period=repeats>1?common.size()/2:common.size(),total=period*repeats;
 if(capture_first&&total>2000000)throw std::runtime_error("capture-first bound");
 audio_tbc::Coefficients coeff{};std::ifstream cf(argv[9]);for(auto&p:coeff)for(auto&o:p)for(auto&v:o)if(!(cf>>v))throw std::runtime_error("TBC coefficients");
 Config config(argv[1]);pin(2);Pipeline decoder(config,true,3);
 analog_timeline::Timeline timeline(coeff);if(!timeline.begin(epoch,origin))throw std::runtime_error("timeline begin");
 analog_timed::Reader reader;if(!reader.begin(session,epoch,origin))throw std::runtime_error("reader begin");
 uint64_t samples=0,frames=0,corrected=0,events=0,edges=0,fields=0,displays=0,mapped=0,invalid=0,checksum=0,blocks=0,peak=0,stalls=0,next_stall=1600000;
 std::vector<uint32_t> words;words.reserve(4096);
 auto output=[&](){analog_timeline::Output o;while(timeline.produce(o)){
  if(o.epoch!=epoch||o.frame!=corrected)throw std::runtime_error("corrected sequence");
  corrected++;if(o.pcm.good!=3)invalid++;checksum=checksum*1099511628211ULL+uint16_t(o.pcm.left)+(uint64_t(uint16_t(o.pcm.right))<<16)+o.pcm.good;
 }};
 auto audio=[&](const unsigned char*p,size_t n){
  if(n>total-samples)throw std::runtime_error("extra samples");words.resize(n);
  for(size_t i=0;i<n;i++){uint64_t pos=samples+i;size_t at=pos<period?size_t(pos):size_t(period+pos%period);
   words[i]=uint32_t(analog_wire::get(p+4*i,4));if(at>=common.size()||words[i]!=common[at])throw std::runtime_error("common mismatch at "+std::to_string(pos));}
  decoder.block_common(words.data(),n,nullptr,false);
  for(size_t i=0;i<decoder.l.size();i++){
   auto l=decoder.l[i],r=decoder.r[i];Record v{l.v,r.v,uint32_t(l.good)|(uint32_t(r.good)<<1),int16_t(quant(l.v,16)),int16_t(quant(r.v,16))};
   if(frames>=gold.size()||memcmp(&v,&gold[frames],sizeof v))throw std::runtime_error("PCM mismatch at "+std::to_string(frames));
   if(!timeline.pcm(epoch,frames++,{v.l16,v.r16,uint8_t(v.good)}))throw std::runtime_error("timeline PCM");output();
  }samples+=n;
 };
 auto timing=[&](const audio_timing::Event&e){analog_timeline::Display d;
  if(!timeline.timing(e,d))throw std::runtime_error("timeline event at "+std::to_string(events));
  events++;edges+=bool(e.flags&1);fields+=bool(e.flags&2);displays+=bool(e.flags&4);mapped+=d.good;output();
 };
 fd=open("/dev/endgame-analog-dma",O_RDWR|O_CLOEXEC|O_NOFOLLOW);if(fd<0)throw std::runtime_error("open");
 uint32_t format=0;if(ioctl(fd,ANALOG_DMA_FORMAT,&format)||format!=analog_timed::magic)throw std::runtime_error("ASH1 endpoint required");
 auto before=status(fd);bool recovered=recover_request&&before.status==28&&before.frontend==0&&!(before.source&0x1c)&&before.produced>=before.consumed&&before.produced-before.consumed==64;
 if((recover_request&&!recovered)||!(before.status&4)||((before.status&264)&&!recovered)||(before.frontend&2)||session<=before.session)throw std::runtime_error("not quiesced/new session");
 analog_dma_start start{session,epoch,origin};if(ioctl(fd,ANALOG_DMA_START_TIMED,&start))throw std::runtime_error("start timed");
 auto deadline=Clock::now()+std::chrono::seconds(15+int(total/8000000));
 while(ioctl(fd,ANALOG_DMA_READY)){if(errno!=EAGAIN||Clock::now()>deadline)throw std::runtime_error("ready");usleep(100);}
 {std::ofstream ready(argv[6]);ready<<"READY\n";if(!ready)throw std::runtime_error("ready file");}
 auto begin=Clock::now();auto cpu=std::clock();bool pinned=false;
 AnalogDmaBuffer queue([&](unsigned char* data){
  if(!pinned){pin(1);pinned=true;}auto st=status(fd);
  if(st.status&264||st.session!=session||st.produced<st.consumed||st.produced-st.consumed>64)throw std::runtime_error("transport fault");
  peak=std::max<uint64_t>(peak,st.produced-st.consumed);
  if(Clock::now()>deadline)throw std::runtime_error("drain timeout");
  ssize_t n=read(fd,data,16384);if(n<0&&errno!=EAGAIN)throw std::runtime_error("read fault errno="+std::to_string(errno)+" status="+std::to_string(st.status)+" produced="+std::to_string(st.produced)+" consumed="+std::to_string(st.consumed));return int(n);
 });
 std::vector<std::array<unsigned char,16384>> captured;
 if(capture_first)captured.reserve(1024);
 auto decode_block=[&](const unsigned char* data){
  if(!analog_timed::accept_batched(reader,data,16384,audio,timing))throw std::runtime_error("ASH1 packet rejected");blocks++;
 };
 double capture_seconds=0;
 try{for(;;){
  if(stall&&samples>=next_stall&&samples<total){usleep(stall*1000);stalls++;next_stall+=1600000;}
  const auto* data=queue.next();if(!data)break;
  if(capture_first){if(captured.size()==1024)throw std::runtime_error("capture limit");captured.emplace_back();memcpy(captured.back().data(),data,16384);}
  else decode_block(data);
  queue.release();
 }
 capture_seconds=std::chrono::duration<double>(Clock::now()-begin).count();
 for(const auto& packet:captured)decode_block(packet.data());
 }catch(...){std::cerr<<"PROGRESS samples="<<samples<<" blocks="<<blocks<<" nominal="<<frames<<" corrected="<<corrected<<" captured="<<captured.size()<<" elapsed="<<std::chrono::duration<double>(Clock::now()-begin).count()<<" cpu="<<double(std::clock()-cpu)/CLOCKS_PER_SEC<<"\n";throw;}
 queue.join();auto final=status(fd);
 if(final.status&264||final.session!=session||!reader.ended||samples!=total||frames!=gold.size()||final.produced!=blocks||final.consumed!=blocks||timeline.fault()||!events||!corrected)throw std::runtime_error("incomplete stream");
 if(ioctl(fd,ANALOG_DMA_STOP))throw std::runtime_error("stop");
 while(!(status(fd).status&4)){if(Clock::now()>deadline)throw std::runtime_error("stop timeout");usleep(100);}
 close(fd);fd=-1;
 std::cout<<"{\"status\":\"PASS\",\"session\":"<<session<<",\"capture_first\":"<<capture_first<<",\"capture_seconds\":"<<capture_seconds<<",\"samples\":"<<samples<<",\"blocks\":"<<blocks<<",\"nominal_frames\":"<<frames<<",\"corrected_frames\":"<<corrected<<",\"invalid_frames\":"<<invalid<<",\"expired\":"<<timeline.expired<<",\"unsupported\":"<<timeline.unsupported<<",\"events\":"<<events<<",\"edges\":"<<edges<<",\"fields\":"<<fields<<",\"displays\":"<<displays<<",\"mapped_displays\":"<<mapped<<",\"checksum\":"<<checksum<<",\"ring_high_water\":"<<peak<<",\"software_high_water\":"<<queue.high_water<<",\"anchor_high_water\":"<<timeline.anchor_peak<<",\"stalls\":"<<stalls<<",\"wall_s\":"<<std::chrono::duration<double>(Clock::now()-begin).count()<<",\"cpu_s\":"<<double(std::clock()-cpu)/CLOCKS_PER_SEC<<"}\n";
 return 0;
 }catch(const std::exception&e){if(fd>=0){ioctl(fd,ANALOG_DMA_STOP);close(fd);}std::cerr<<"FAILED: "<<e.what()<<"\n";return 1;}}
