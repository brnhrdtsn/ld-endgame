// Physical ASH1 decode plus corrected PCM return; reference checks retained.
#define ENDGAME_ANALOG_LIBRARY
#include "hps_analog_bench.cpp"
#include "../hps/analog_timed_batch.hpp"
#include "../hps/analog_audio_timeline.hpp"
#include "../hps/analog_live_resampler.hpp"
#include "../hps/linux/analog_dma_uapi.h"
#include "analog_dma_buffer.hpp"
#include "audio_return_device.hpp"
#include "analog_audio_first.hpp"
#include <memory>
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
static analog_dma_status status(int fd){analog_dma_status s{};if(AudioTransferProfile::instance().call(0,[&]{return ioctl(fd,ANALOG_DMA_STATUS,&s);}))throw std::runtime_error("status ioctl");return s;}
int main(int argc,char**argv){int fd=-1;try{
 if(argc<10||argc>17)throw std::runtime_error("usage: timed-consumer coeff common pcm session epoch ready repeats stall_ms tbc_coeff [audio-first-44100]");
 auto common=load<uint32_t>(argv[2]);auto gold=load<Record>(argv[3]);
 uint64_t session=std::stoull(argv[4]),epoch=std::stoull(argv[5]),origin=39900000;
 unsigned repeats=unsigned(std::stoul(argv[7])),stall=unsigned(std::stoul(argv[8]));
 if(!session||!epoch||!repeats||repeats>40||(stall!=0&&stall!=20)||(repeats>1&&common.size()%2))throw std::runtime_error("arguments");
 bool transport_only=std::getenv("ENDGAME_ANALOG_TRANSPORT_ONLY")!=nullptr;
 bool decode_only=std::getenv("ENDGAME_ANALOG_DECODE_ONLY")!=nullptr;bool quiet_output=transport_only||decode_only;
 if(transport_only&&decode_only)throw std::runtime_error("conflicting diagnostic modes");
 bool recover_request=false,recover_source=false,capture_first=false,muted=false,continuous=false,realtime=false,audio_first_44100=false;for(int i=10;i<argc;i++){std::string option=argv[i];if(option=="audio-first-44100")audio_first_44100=true;else if(option=="recover-full")recover_request=true;else if(option=="recover-source")recover_source=true;else if(option=="realtime")realtime=true;else if(option=="continuous")continuous=true;else if(option=="muted")muted=true;else if(option=="capture-first")capture_first=true;else throw std::runtime_error("mode");}
 if(quiet_output&&!audio_first_44100)throw std::runtime_error("diagnostics require audio-first-44100");
 if(continuous&&(repeats!=1||common.size()!=4))throw std::runtime_error("continuous manifest");
 uint64_t common_hash=14695981039346656037ULL,expected_hash=continuous?(uint64_t(common[2])|(uint64_t(common[3])<<32)):0;
 uint64_t period=continuous?(uint64_t(common[0])|(uint64_t(common[1])<<32)):repeats>1?common.size()/2:common.size(),total=period*repeats;
 if(capture_first&&total>2000000)throw std::runtime_error("capture-first bound");
 audio_tbc::Coefficients coeff{};std::ifstream cf(argv[9]);for(auto&p:coeff)for(auto&o:p)for(auto&v:o)if(!(cf>>v))throw std::runtime_error("TBC coefficients");
 Config config(argv[1]);pin(2);if(realtime){sched_param policy{};policy.sched_priority=10;if(sched_setscheduler(0,SCHED_RR,&policy))throw std::runtime_error("realtime scheduling");}Pipeline decoder(config,true,3);
 const char* mode=audio_first_44100?std::getenv("ENDGAME_ANALOG_RESAMPLER"):nullptr;
 auto quality=analog_live::quality(mode?mode:"best");
 std::unique_ptr<analog_live::Resampler> filter;
 std::function<audio_tbc::PCM(const audio_tbc::PCM*,uint32_t)> interpolate;
 if(quality!=analog_live::Quality::best){
  filter=std::make_unique<analog_live::Resampler>(coeff,quality);
  interpolate=[&](const audio_tbc::PCM* window,uint32_t fraction){
   unsigned good=3;
   for(unsigned i=0;i<64;++i)good&=window[i].good;
   return filter->sample((fraction*147u)>>20,window,good);
  };
 }
 const char* pal_env = std::getenv("ENDGAME_PAL_MODE");
 const uint32_t line_ticks = (pal_env && std::string(pal_env) == "1") ? 1728u : 1716u;
 analog_timeline::Timeline timeline(coeff,audio_first_44100?44100:48000,interpolate,line_ticks);if(!timeline.begin(epoch,origin))throw std::runtime_error("timeline begin");
 analog_timed::Reader reader;if(!reader.begin(session,epoch,origin))throw std::runtime_error("reader begin");
 uint64_t samples=0,frames=0,corrected=0,events=0,edges=0,fields=0,displays=0,mapped=0,invalid=0,checksum=0,blocks=0,stalls=0,next_stall=1600000;
 std::atomic<uint64_t> peak{0};
 std::vector<uint32_t> words;words.reserve(4096);
 AudioReturnDevice return_io;audio_return::Writer<AudioReturnDevice> return_audio(return_io);
 audio_stream::ReturnFormat return_format;if(audio_first_44100)return_format.rate=44100;
 unsigned prefill_packets=32;
 if(const char* value=std::getenv("ENDGAME_ANALOG_PREFILL_PACKETS")){std::string text(value);size_t used=0;auto n=std::stoul(text,&used);if(used!=text.size()||n<1||n>64)throw std::invalid_argument("analog prefill packets");prefill_packets=unsigned(n);}
 const char* trace_path=std::getenv("ENDGAME_AUDIO_STARTUP_TRACE");
 AudioStartupTrace startup_trace;unsigned traced_displays=0;
 std::unique_ptr<AnalogAudioFirst<decltype(return_audio)>> first_output;
 if(audio_first_44100&&!quiet_output)first_output=std::make_unique<AnalogAudioFirst<decltype(return_audio)>>(return_audio,epoch,muted,[]{pin(0);},prefill_packets,trace_path?&startup_trace:nullptr);
 else if(!quiet_output)return_audio.begin(epoch,0,return_format,false);std::array<audio_return::Sample,256> pending_pcm{};unsigned pending_count=0;uint64_t pending_first=0,next_map=0;
 auto flush_pcm=[&](){if(pending_count){if(decode_only){pending_count=0;return;}if(first_output)first_output->pcm(pending_first,pending_pcm.data(),pending_count);else return_audio.pcm(epoch,pending_first,pending_pcm.data(),pending_count);pending_count=0;}};
 auto output=[&](){analog_timeline::Output o;while(timeline.produce(o)){
  if(o.epoch!=epoch||o.frame!=corrected)throw std::runtime_error("corrected sequence");
  if(!pending_count)pending_first=o.frame;pending_pcm[pending_count++]={o.pcm.left,o.pcm.right,o.pcm.good};if(pending_count==256)flush_pcm();
  corrected++;if(o.pcm.good!=3)invalid++;checksum=checksum*1099511628211ULL+uint16_t(o.pcm.left)+(uint64_t(uint16_t(o.pcm.right))<<16)+o.pcm.good;
 }};
 auto audio=[&](const unsigned char*p,size_t n){
  if(n>total-samples)throw std::runtime_error("extra samples");words.resize(n);
  for(size_t i=0;i<n;i++){uint64_t pos=samples+i;size_t at=pos<period?size_t(pos):size_t(period+pos%period);
   words[i]=uint32_t(analog_wire::get(p+4*i,4));if(continuous)common_hash=(common_hash^words[i])*1099511628211ULL;else if(at>=common.size()||words[i]!=common[at])throw std::runtime_error("common mismatch at "+std::to_string(pos));}
  if(transport_only){samples+=n;return;}
  decoder.block_common(words.data(),n,nullptr,true);
  for(size_t i=0;i<decoder.l.size();i++){
   auto l=decoder.l[i],r=decoder.r[i];Record v{l.v,r.v,uint32_t(l.good)|(uint32_t(r.good)<<1),int16_t(quant(l.v,16)),int16_t(quant(r.v,16))};
   if(frames>=gold.size()||memcmp(&v,&gold[frames],sizeof v))throw std::runtime_error("PCM mismatch at "+std::to_string(frames));
   if(!timeline.pcm(epoch,frames++,{v.l16,v.r16,uint8_t(v.good)}))throw std::runtime_error("timeline PCM");output();
  }samples+=n;
 };
 auto timing=[&](const audio_timing::Event&e){analog_timeline::Display d;
  if(e.startup()){events++;if(trace_path){startup_trace.add("fpga_audio_submit",e.edge_rf,e.display_rf,e.epoch,e.flags);startup_trace.add("fpga_audio_delivery",e.field_rf,e.display_rf,e.cycles,e.flags);}return;}
  if(transport_only){events++;edges+=bool(e.flags&1);fields+=bool(e.flags&2);displays+=bool(e.flags&4);return;}
  if(!timeline.timing(e,d))throw std::runtime_error("timeline event at "+std::to_string(events));
  while(next_map<timeline.mapping_count()){analog_timeline::Mapping m;if(!timeline.mapping_at(next_map,m))throw std::runtime_error("late audio map");if(!audio_first_44100)return_audio.map(m.epoch,m.rf,m.field,m.frame);next_map++;}
  if(trace_path&&(e.flags&4)&&traced_displays++<120){startup_trace.add("display",e.cycles,e.display_rf,d.frame,d.good);startup_trace.add("display_progress",e.sequence,corrected,frames,samples);}
  events++;edges+=bool(e.flags&1);fields+=bool(e.flags&2);displays+=bool(e.flags&4);mapped+=d.good;output();
 };
 fd=open("/dev/endgame-analog-dma",O_RDWR|O_CLOEXEC|O_NOFOLLOW);if(fd<0)throw std::runtime_error("open");
 uint32_t format=0;if(ioctl(fd,ANALOG_DMA_FORMAT,&format)||(format!=analog_timed::magic&&!(audio_first_44100&&format==0x31485345)))throw std::runtime_error("ASH1 endpoint required");
 auto before=status(fd);bool recovered_source=recover_source&&before.status==220&&before.frontend==0&&(before.source&0x1c)==4&&before.produced>=before.consumed&&before.produced-before.consumed<=64;bool recovered=recovered_source||(recover_request&&before.status==28&&before.frontend==0&&!(before.source&0x1c)&&before.produced>=before.consumed&&before.produced-before.consumed==64);
 if((recover_source&&!recovered_source)||(recover_request&&!recovered)||!(before.status&4)||((before.status&264)&&!recovered)||(before.frontend&2)||session<=before.session)throw std::runtime_error("not quiesced/new session");
 analog_dma_start start{session,epoch,origin};if(ioctl(fd,ANALOG_DMA_START_TIMED,&start))throw std::runtime_error("start timed");
 auto deadline=Clock::now()+std::chrono::seconds(15+int(total/8000000));
 while(ioctl(fd,ANALOG_DMA_READY)){if(errno!=EAGAIN||Clock::now()>deadline)throw std::runtime_error("ready");usleep(100);}
 if(ioctl(fd,ANALOG_DMA_FORMAT,&format)||format!=analog_timed::magic)throw std::runtime_error("active ASH1 endpoint required");
 if(!first_output&&!quiet_output)return_audio.mute(muted);
 {std::ofstream ready(argv[6]);ready<<"READY\n";if(!ready)throw std::runtime_error("ready file");}
 auto begin=Clock::now();auto cpu=std::clock();bool pinned=false;unsigned status_divider=0;analog_dma_status observed{};
 AnalogDmaBuffer queue([&](unsigned char* data){
  if(!pinned){pin(1);if(audio_first_44100){sched_param p{};p.sched_priority=10;if(sched_setscheduler(0,SCHED_RR,&p))throw std::runtime_error("DMA reader scheduling");}pinned=true;}
  // Driver read rechecks session, format, fault and ownership on every block.
  // This extra status request only samples diagnostics; never gates ownership.
  if(!audio_first_44100||!(status_divider++%64))observed=status(fd);auto st=observed;
  if(st.status&264||st.session!=session||st.produced<st.consumed||st.produced-st.consumed>64)throw std::runtime_error("transport fault");
  uint64_t depth=st.produced-st.consumed,prev=peak.load(std::memory_order_relaxed);
  while(depth>prev&&!peak.compare_exchange_weak(prev,depth,std::memory_order_relaxed)){}
  if(Clock::now()>deadline)throw std::runtime_error("drain timeout");
  ssize_t n=AudioTransferProfile::instance().call(1,[&]{return read(fd,data,16384);});if(n<0&&errno!=EAGAIN)throw std::runtime_error("read fault errno="+std::to_string(errno)+" status="+std::to_string(st.status)+" produced="+std::to_string(st.produced)+" consumed="+std::to_string(st.consumed));return int(n);
 },audio_first_44100?200:20);
 std::vector<std::array<unsigned char,16384>> captured;
 if(capture_first)captured.reserve(1024);
 auto decode_block=[&](const unsigned char* data){
  if(!analog_timed::accept_batched(reader,data,16384,audio,timing))throw std::runtime_error("ASH1 packet rejected");blocks++;
  // Publish the partial tail before waiting for another DMA block or video drain.
  if(!first_output||samples==total)flush_pcm();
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
 }catch(...){std::cerr<<"PROGRESS samples="<<samples<<" blocks="<<blocks<<" nominal="<<frames<<" corrected="<<corrected<<" return_maps="<<next_map<<" return_control="<<return_io.read(1)<<" return_faults="<<return_io.read(14)<<" return_mailbox="<<return_io.read(17)<<" ring_high_water="<<peak.load(std::memory_order_relaxed)<<" software_queued="<<queue.queued()<<" dsp_left_s="<<decoder.left_s<<" dsp_right_wait_s="<<decoder.right_s<<" captured="<<captured.size()<<" elapsed="<<std::chrono::duration<double>(Clock::now()-begin).count()<<" cpu="<<double(std::clock()-cpu)/CLOCKS_PER_SEC<<"\n";throw;}
 queue.join();
 const char* finish_phase="flush";
 try{flush_pcm();finish_phase="worker drain";if(first_output)first_output->finish();else return_audio.stop();}
 catch(...){std::cerr<<"FINAL_PROGRESS phase="<<finish_phase<<" samples="<<samples<<" nominal="<<frames<<" corrected="<<corrected<<" return_control="<<return_io.read(1)<<" return_faults="<<return_io.read(14)<<" pending="<<pending_count<<"\n";throw;}
 if(trace_path)startup_trace.save(trace_path);
 auto final=status(fd);
 if(final.status&264||final.session!=session||!reader.ended||samples!=total||(continuous&&common_hash!=expected_hash)||final.produced!=blocks||final.consumed!=blocks||!events||(!transport_only&&(frames!=gold.size()||timeline.fault()||!corrected)))throw std::runtime_error("incomplete stream");
 if(ioctl(fd,ANALOG_DMA_STOP))throw std::runtime_error("stop");
 while(!(status(fd).status&4)){if(Clock::now()>deadline)throw std::runtime_error("stop timeout");usleep(100);}
 if(!quiet_output){usleep(150000);return_audio.mute();return_audio.check();}
 close(fd);fd=-1;
 std::cout<<"{\"status\":\""<<(transport_only?"TRANSPORT_PASS":decode_only?"DECODE_PASS":"PASS")<<"\",\"session\":"<<session<<",\"capture_first\":"<<capture_first<<",\"capture_seconds\":"<<capture_seconds<<",\"samples\":"<<samples<<",\"blocks\":"<<blocks<<",\"nominal_frames\":"<<frames<<",\"corrected_frames\":"<<corrected<<",\"invalid_frames\":"<<invalid<<",\"expired\":"<<timeline.expired<<",\"unsupported\":"<<timeline.unsupported<<",\"events\":"<<events<<",\"edges\":"<<edges<<",\"fields\":"<<fields<<",\"displays\":"<<displays<<",\"mapped_displays\":"<<mapped<<",\"checksum\":"<<checksum<<",\"ring_high_water\":"<<peak.load(std::memory_order_relaxed)<<",\"software_high_water\":"<<queue.high_water<<",\"audio_prefill_packets\":"<<prefill_packets<<",\"anchor_high_water\":"<<timeline.anchor_peak<<",\"stalls\":"<<stalls<<",\"wall_s\":"<<std::chrono::duration<double>(Clock::now()-begin).count()<<",\"cpu_s\":"<<double(std::clock()-cpu)/CLOCKS_PER_SEC<<"}\n";
 return 0;
 }catch(const std::exception&e){if(fd>=0){ioctl(fd,ANALOG_DMA_STOP);close(fd);}std::cerr<<"FAILED: "<<e.what()<<"\n";return 1;}}
