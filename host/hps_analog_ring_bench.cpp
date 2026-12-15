#define ENDGAME_ANALOG_LIBRARY
#include "hps_analog_bench.cpp"
#include "../hps/analog_block.hpp"
#include "../hps/efm_dma_ring.h"
#include <atomic>
#include <mutex>
#ifndef ANALOG_DECODE_BLOCKS
#define ANALOG_DECODE_BLOCKS 1
#endif
static_assert(ANALOG_DECODE_BLOCKS==1||ANALOG_DECODE_BLOCKS==2);
using namespace analog_wire;
struct Ring {
 efm_dma_ring state{};std::mutex lock;std::array<std::array<uint8_t,bytes>,64> data{};
 Ring(){if(!efm_ring_init(&state,64)||!efm_ring_start(&state))throw std::runtime_error("ring init");}
};
static std::vector<uint32_t> load(const char* path){std::ifstream f(path,std::ios::binary|std::ios::ate);auto n=f.tellg();if(!f||n<=0||n%4)throw std::runtime_error("input");std::vector<uint32_t> d(size_t(n)/4);f.seekg(0);f.read(reinterpret_cast<char*>(d.data()),n);if(!f)throw std::runtime_error("input read");return d;}
int main(int argc,char** argv){try {
 if(argc!=9)throw std::runtime_error("usage: analog-ring coeff input output repeats stall_ms period_ms cpu worker");
 Config config(argv[1]);auto input=load(argv[2]);int repeats=std::stoi(argv[4]),stall_ms=std::stoi(argv[5]),period_ms=std::stoi(argv[6]),cpu=std::stoi(argv[7]),worker=std::stoi(argv[8]);
 if(repeats<1||stall_ms<0||period_ms<0||(stall_ms&&!period_ms))throw std::runtime_error("args");
 const uint64_t total=uint64_t(input.size())*repeats,origin=39900000,epoch=7;pin(cpu);Pipeline decoder(config,true,worker);Reader reader;reader.begin(1,epoch,origin);
 auto ring=std::make_unique<Ring>();std::atomic<bool> done=false,cancel=false;std::exception_ptr producer_error;
 double producer_late=0;uint64_t producer_blocks=0;auto start=Clock::now();auto cpu_start=std::clock();
 std::thread producer([&]{try {pin(cpu<0?-1:0);std::array<uint32_t,samples> block{};uint64_t position=0,seq=0;
  while(position<total&&!cancel){uint32_t n=uint32_t(std::min<uint64_t>(samples,total-position));auto target=start+std::chrono::duration_cast<Clock::duration>(std::chrono::duration<double>((position+n)/8000000.0));std::this_thread::sleep_until(target);producer_late=std::max(producer_late,std::chrono::duration<double>(Clock::now()-target).count());
   efm_ring_token token{};unsigned slot;
   {std::lock_guard guard(ring->lock);if(!efm_ring_issue(&ring->state,&token,&slot))break;}
   for(uint32_t i=0;i<n;i++)block[i]=input[(position+i)%input.size()];
   encode(ring->data[slot].data(),block.data(),n,1,epoch,origin,seq,position,position+n==total);
   {std::lock_guard guard(ring->lock);if(!efm_ring_complete(&ring->state,token,bytes,1))break;}
   position+=n;seq++;producer_blocks++;
  }
 }catch(...){producer_error=std::current_exception();}done=true;});
 std::array<uint8_t,bytes> scratch{};std::vector<uint32_t> decoded_input;decoded_input.reserve(samples*ANALOG_DECODE_BLOCKS);uint64_t committed_frames=0,committed_checksum=0,consumed=0,stalls=0;double max_service=0;double next_stall=period_ms/1000.0;bool transport_fault=false;
 FILE* file=std::string(argv[3])=="-"?nullptr:fopen(argv[3],"wb");
 if(!file&&std::string(argv[3])!="-"){cancel=true;producer.join();throw std::runtime_error("output");}
 try {for(;;){
  if(stall_ms&&consumed/8000000.0>=next_stall){std::this_thread::sleep_for(std::chrono::milliseconds(stall_ms));stalls++;next_stall+=period_ms/1000.0;}
  efm_ring_token token{};unsigned slot=0;size_t n=0;bool acquired=false,finished=false;
  {std::lock_guard guard(ring->lock);if(ring->state.state==EFM_RING_FAULT){transport_fault=true;break;}acquired=efm_ring_acquire(&ring->state,&token,&slot,&n);finished=done&&ring->state.consumed==ring->state.published;}
  if(!acquired){if(finished)break;std::this_thread::sleep_for(std::chrono::microseconds(20));continue;}
  std::copy(ring->data[slot].begin(),ring->data[slot].end(),scratch.begin());
  {std::lock_guard guard(ring->lock);if(!efm_ring_release(&ring->state,token)){transport_fault=true;break;}}
  if(!reader.accept(scratch.data(),n,decoded_input,true))throw std::runtime_error("wire validation");
  if(decoded_input.size()<samples*ANALOG_DECODE_BLOCKS&&!reader.ended)continue;
  auto a=Clock::now();decoder.block_common(decoded_input.data(),decoded_input.size(),nullptr,false);auto b=Clock::now();max_service=std::max(max_service,std::chrono::duration<double>(b-a).count());
  (void)pcm_time_thirds(origin,decoder.outputs?decoder.outputs-1:0);
  {std::lock_guard guard(ring->lock);if(ring->state.state!=EFM_RING_RUNNING){transport_fault=true;break;}
   // This fence models publication only. A real fault must also invalidate already
   // queued PCM out of band; no display/HDMI consumer exists in this benchmark.
   committed_frames=decoder.outputs;committed_checksum=decoder.checksum;
   if(file)for(size_t i=0;i<decoder.l.size();i++){auto l=decoder.l[i],r=decoder.r[i];Record v{l.v,r.v,uint32_t(l.good)|(uint32_t(r.good)<<1),int16_t(quant(l.v,16)),int16_t(quant(r.v,16))};if(fwrite(&v,sizeof v,1,file)!=1)throw std::runtime_error("write");}
  }
  consumed+=decoded_input.size();decoded_input.clear();
 }}catch(...){cancel=true;producer.join();if(file)fclose(file);throw;}
 cancel=true;producer.join();if(file)fclose(file);if(producer_error)std::rethrow_exception(producer_error);
 auto& state=ring->state;bool complete=!transport_fault&&reader.ended&&consumed==total;
 // Stop/drain model; producer joined, no reader lease remains. Physical driver
 // must independently establish AXI drain and cache visibility.
 efm_ring_stop(&state);if(!efm_ring_quiesced(&state,1))throw std::runtime_error("quiescence");
 std::cout<<"{\"complete\":"<<(complete?"true":"false")<<",\"fault\":"<<(transport_fault?"true":"false")<<",\"fault_code\":"<<state.fault<<",\"frames\":"<<committed_frames<<",\"checksum\":"<<committed_checksum<<",\"consumed_samples\":"<<consumed<<",\"source_seconds\":"<<total/8000000.0<<",\"wall_seconds\":"<<std::chrono::duration<double>(Clock::now()-start).count()<<",\"cpu_seconds\":"<<double(std::clock()-cpu_start)/CLOCKS_PER_SEC<<",\"ring_high_water\":"<<state.high_water<<",\"producer_blocks\":"<<producer_blocks<<",\"producer_lateness_ms\":"<<producer_late*1000<<",\"max_decode_block_ms\":"<<max_service*1000<<",\"injected_stalls\":"<<stalls<<"}\n";
 return 0;
 }catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}}
