// Offline HPS feasibility probe: exact current nominal analog DSP, no FPGA I/O.
#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdint>
#include <ctime>
#include <exception>
#include <sys/resource.h>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <iostream>
#include <limits>
#include <mutex>
#include <sched.h>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>
#ifdef __aarch64__
#include <arm_neon.h>
#endif
// Set to 1 to reproduce the initial wide-lane FIR implementation.
#ifndef ANALOG_WIDE_FIR
#define ANALOG_WIDE_FIR 0
#endif
using Clock=std::chrono::steady_clock;
struct Sample { int32_t v=0; bool good=false; };
static int32_t wrap(int64_t v,int bits) {return int32_t((uint64_t(v)+(1ULL<<(bits-1)))&((1ULL<<bits)-1))-(1<<(bits-1));}
static bool fits(int64_t v,int bits) {return v>=-(1LL<<(bits-1)) && v<(1LL<<(bits-1));}
static int32_t quant(int32_t v,int bits) {int sh=24-bits;return int32_t(std::clamp((int64_t(v)+(1LL<<(sh-1)))>>sh,-(1LL<<(bits-1)),(1LL<<(bits-1))-1));}
static void pin(int cpu) {if(cpu<0)return;cpu_set_t s;CPU_ZERO(&s);CPU_SET(cpu,&s);if(sched_setaffinity(0,sizeof s,&s))throw std::runtime_error("affinity");}
template<int N,int D,int Shift,int Width> struct Fir {
 static constexpr int Cap=[] {int n=1;while(n<N)n*=2;return n;}();
 using Stored=std::conditional_t<((N==101||N==801)&&!ANALOG_WIDE_FIR),int16_t,int32_t>;
 std::array<Stored,Cap*2> history{};std::array<int32_t,N> k{};std::array<int16_t,N> k16{};
 int head=0,phase=0,consecutive=0;bool neon;
 Fir(const std::vector<int32_t>& c,bool nv):neon(nv) {if(c.size()!=N)throw std::runtime_error("coeff size");std::copy(c.begin(),c.end(),k.begin());for(int i=0;i<N;i++)k16[i]=int16_t(k[i]);for(int i=0;i<N;i++)if(k[i]!=k[N-1-i])throw std::runtime_error("not symmetric");}
 bool push(Sample s,Sample& out) {
  history[head]=history[head+Cap]=s.good?s.v:0;int end=head+Cap;head=(head+1)&(Cap-1);
  consecutive=s.good?std::min(consecutive+1,N):0;
  if(++phase!=D)return false;
  phase=0;
  const Stored* x=history.data()+end-N+1;int i=0;int64_t sum=int64_t(x[N/2])*k[N/2];
#ifdef __aarch64__
  if(neon) {
   if constexpr(N==101&&!ANALOG_WIDE_FIR) {
    // RF input is signed 11 bits; symmetric pair and Q17 coefficients fit int16.
    int32x4_t a=vdupq_n_s32(0),b=a;
    for(;i+8<=N/2;i+=8){auto lo=vld1q_s16(x+i);auto hi=vrev64q_s16(vld1q_s16(x+N-i-8));hi=vextq_s16(hi,hi,4);auto pair=vaddq_s16(lo,hi);auto c=vld1q_s16(k16.data()+i);a=vmlal_s16(a,vget_low_s16(pair),vget_low_s16(c));b=vmlal_s16(b,vget_high_s16(pair),vget_high_s16(c));}
    sum+=int64_t(vaddlvq_s32(a))+vaddlvq_s32(b);
   } else if constexpr(N==801&&!ANALOG_WIDE_FIR) {
    // Proven common output <=27153. Mixer cannot enlarge it. Each of eight
    // independent accumulation lanes is bounded below 826 million; no narrowing.
    int32x4_t a=vdupq_n_s32(0),b=a;sum=0;
    for(;i+8<=N;i+=8){auto v=vld1q_s16(x+i);auto c=vld1q_s16(k16.data()+i);a=vmlal_s16(a,vget_low_s16(v),vget_low_s16(c));b=vmlal_s16(b,vget_high_s16(v),vget_high_s16(c));}
    sum=int64_t(vaddlvq_s32(a))+vaddlvq_s32(b);
    for(;i<N;i++)sum+=int64_t(x[i])*k[i];
   } else {
    int64x2_t a=vdupq_n_s64(0),b=a;
    for(;i+4<=N/2;i+=4){auto lo=vld1q_s32(x+i);auto hi=vrev64q_s32(vld1q_s32(x+N-i-4));hi=vextq_s32(hi,hi,2);auto pair=vaddq_s32(lo,hi);auto c=vld1q_s32(k.data()+i);a=vmlal_s32(a,vget_low_s32(pair),vget_low_s32(c));b=vmlal_s32(b,vget_high_s32(pair),vget_high_s32(c));}
    sum+=vaddvq_s64(vaddq_s64(a,b));
   }
  }
#endif
  for(;i<N/2;i++)sum+=int64_t(x[i]+x[N-1-i])*k[i];
  int64_t rounded=(sum+(1LL<<(Shift-1)))>>Shift;out={wrap(rounded,Width),consecutive==N&&fits(rounded,Width)};return true;
 }
};
struct Config {std::vector<int32_t> common,channel,low,res,osc;int b0,b1,a1;uint32_t step[2];
 explicit Config(const char* path) {std::ifstream f(path,std::ios::binary);auto read=[&](int n){std::vector<int32_t> v(n);f.read(reinterpret_cast<char*>(v.data()),n*4);if(!f)throw std::runtime_error("coeff read");return v;};common=read(101);channel=read(801);low=read(401);res=read(504);osc=read(4096);auto p=read(5);b0=p[0];b1=p[1];a1=p[2];step[0]=uint32_t(p[3]);step[1]=uint32_t(p[4]);
 int64_t common_abs=0;for(int v:common){common_abs+=std::abs(v);if(std::abs(v)>32767)throw std::runtime_error("common coefficient bound");}
 int64_t mix_bound=(common_abs*1023+4096)>>13;if(mix_bound>32767)throw std::runtime_error("mixer storage bound");
 for(int lane=0;lane<8;lane++){int64_t bound=0;for(int n=lane;n<801;n+=8){if(std::abs(channel[n])>32767)throw std::runtime_error("channel coefficient bound");bound+=std::abs(channel[n])*mix_bound;}if(bound>2147483647)throw std::runtime_error("channel lane bound");}
 // Common SIMD accumulation uses paired samples; conservative whole-dot bound.
 if(common_abs*1023>2147483647)throw std::runtime_error("common lane bound");
 for(int v:osc)if(v<-32767||v>32767)throw std::runtime_error("oscillator coefficient bound");
 }
};
struct Channel {
 const Config& c;Fir<801,20,17,18> fi,fq;Fir<401,8,11,24> low;
 uint32_t phase=0,step;int32_t prev_phase=0,px=0,py=0;bool prev_good=false;
 std::array<int32_t,21> ring{};int head=0,good_count=0;uint64_t source=0,next_pos=0,frame=0;
 Channel(const Config& cc,int ch,bool nv):c(cc),fi(c.channel,nv),fq(c.channel,nv),low(c.low,nv),step(c.step[ch]){}
 bool push(Sample s,Sample& out) {
  unsigned idx=phase>>20;phase+=step;Sample i,q;
  bool ready=fi.push({int32_t((int64_t(s.v)*c.osc[idx]+16384)>>15),s.good},i);
  bool qr=fq.push({int32_t((int64_t(s.v)*-c.osc[(idx+3072)&4095]+16384)>>15),s.good},q);
  if(ready!=qr)throw std::runtime_error("IQ cadence");
  if(!ready)return false;
  constexpr int angles[]={2097152,1238021,654136,332050,166669,83416,41718,20860,10430,5215,2608,1304,652,326,163,81};
  int32_t x=std::abs(i.v),y=i.v<0?-q.v:q.v,z=i.v<0?(q.v<0?-8388608:8388608):0;
  for(int n=0;n<16;n++){int32_t old=x;if(y>=0){x+=y>>n;y-=old>>n;z+=angles[n];}else{x-=y>>n;y+=old>>n;z-=angles[n];}}
  int32_t p=wrap(z,24),delta=wrap(int64_t(p)-prev_phase,24);bool pg=i.good&&q.good&&x>=53;bool dg=pg&&prev_good;prev_phase=p;prev_good=pg;
  Sample de;
  if(dg) {int64_t d=(int64_t(c.b0)*delta+int64_t(c.b1)*px+int64_t(c.a1)*py+65536)>>17;px=delta;py=wrap(d,24);de={quant(py,18),fits(d,24)};}
  else {px=py=0;de={0,false};}
  Sample a;if(!low.push(de,a))return false;
  ring[head]=a.good?quant(a.v,18):0;good_count=a.good?std::min(good_count+1,21):0;
  int newest=head;head=(head+1)%21;uint64_t pos=source++;if(pos!=next_pos)return false;
  int rp=int(frame%24);int64_t sum=0;for(int k=0;k<21;k++){sum+=int64_t(ring[(newest+21-k)%21])*c.res[rp+24*k];}
  int64_t value=(sum+1024)>>11;bool good=good_count==21&&fits(value,24);out={good?int32_t(value):0,good};frame++;next_pos=frame*25/24;return true;
 }
 void block(const std::vector<Sample>& input,std::vector<Sample>& output) {output.clear();for(auto s:input){Sample v;if(push(s,v))output.push_back(v);}}
};
struct Record {int32_t left,right;uint32_t good;int16_t l16,r16;};static_assert(sizeof(Record)==16);
struct Pipeline {
 Fir<101,5,13,18> common;Channel left,right;std::vector<Sample> mid,l,r;bool threaded;
 std::mutex gate_mu;std::condition_variable gate_cv;bool work_ready=false,done=false;std::exception_ptr worker_error;std::thread worker;
 double common_s=0,left_s=0,right_s=0;uint64_t outputs=0,checksum=0;
 void wait_worker() {std::unique_lock lock(gate_mu);gate_cv.wait(lock,[&]{return !work_ready||done;});}
 Pipeline(const Config& c,bool nv,int worker_cpu):common(c.common,nv),left(c,0,nv),right(c,1,nv),threaded(worker_cpu>=0) {
  if(threaded)worker=std::thread([this,worker_cpu]{
   try {pin(worker_cpu);}
   catch(...) {std::lock_guard lock(gate_mu);worker_error=std::current_exception();done=true;gate_cv.notify_all();return;}
   for(;;) {
    {std::unique_lock lock(gate_mu);gate_cv.wait(lock,[&]{return work_ready||done;});if(done&&!work_ready)break;}
    try {right.block(mid,r);}
    catch(...) {std::lock_guard lock(gate_mu);worker_error=std::current_exception();work_ready=false;done=true;gate_cv.notify_all();return;}
    {std::lock_guard lock(gate_mu);work_ready=false;}
    gate_cv.notify_one();
   }
  });
 }
 ~Pipeline(){if(threaded&&worker.joinable()){{std::lock_guard lock(gate_mu);done=true;}gate_cv.notify_all();worker.join();}}
 void block(const uint16_t* data,size_t count,FILE* file,bool profile) {
  auto t=profile?Clock::now():Clock::time_point{};mid.clear();mid.reserve(count/5+1);
  for(size_t n=0;n<count;n++){Sample s;if(common.push({2*int32_t(data[n]&1023)-1023,bool(data[n]&1024)},s))mid.push_back(s);}
  finish(file,profile,t);
 }
 void block_common(const uint32_t* data,size_t count,FILE* file,bool profile) {
  auto t=profile?Clock::now():Clock::time_point{};mid.resize(count);
  for(size_t n=0;n<count;n++){int32_t v=wrap(data[n]&65535,16);if(v<-32767||v>32767)throw std::runtime_error("common sample bound");mid[n]={v,bool(data[n]&65536)};}
  finish(file,profile,t);
 }
 void finish(FILE* file,bool profile,Clock::time_point t) {
  auto a=profile?Clock::now():t;
  if(threaded){{std::lock_guard lock(gate_mu);if(worker_error)std::rethrow_exception(worker_error);work_ready=true;}gate_cv.notify_one();}
  try {left.block(mid,l);}
  catch(...) {if(threaded)wait_worker();throw;}
  auto b=profile?Clock::now():t;
  if(threaded){wait_worker();if(worker_error)std::rethrow_exception(worker_error);}else right.block(mid,r);
  auto e=profile?Clock::now():t;
  if(profile){common_s+=std::chrono::duration<double>(a-t).count();left_s+=std::chrono::duration<double>(b-a).count();right_s+=std::chrono::duration<double>(e-b).count();}
  if(l.size()!=r.size())throw std::runtime_error("stereo cadence");
  for(size_t n=0;n<l.size();n++){Record v{l[n].v,r[n].v,uint32_t(l[n].good)|(uint32_t(r[n].good)<<1),int16_t(quant(l[n].v,16)),int16_t(quant(r[n].v,16))};checksum=checksum*33+uint32_t(v.left)+uint32_t(v.right)+v.good;outputs++;if(file&&fwrite(&v,sizeof v,1,file)!=1)throw std::runtime_error("output");}
 }
};
#ifndef ENDGAME_ANALOG_LIBRARY
int main(int argc,char** argv) {try {
 if(argc!=11&&argc!=12)throw std::runtime_error("usage: analog coeff input output repeats chunk cpu worker neon profile paced [common]");
 bool reduced=argc==12;if(reduced&&std::string(argv[11])!="common")throw std::runtime_error("input mode");
 Config c(argv[1]);std::ifstream f(argv[2],std::ios::binary|std::ios::ate);if(!f)throw std::runtime_error("input");auto bytes=f.tellg();int item_size=reduced?4:2;if(bytes<0||bytes%item_size)throw std::runtime_error("input size");
 size_t count=size_t(bytes)/item_size;std::vector<uint16_t> input(reduced?0:count);std::vector<uint32_t> common_input(reduced?count:0);f.seekg(0);f.read(reduced?reinterpret_cast<char*>(common_input.data()):reinterpret_cast<char*>(input.data()),bytes);if(!f)throw std::runtime_error("input read");double rate=reduced?8000000.0:40000000.0;
 int repeats=std::stoi(argv[4]),chunk=std::stoi(argv[5]),cpu=std::stoi(argv[6]),wc=std::stoi(argv[7]);if(repeats<1||chunk<1||count==0)throw std::runtime_error("args");pin(cpu);
 FILE* output=std::string(argv[3])=="-"?nullptr:fopen(argv[3],"wb");if(!output&&std::string(argv[3])!="-")throw std::runtime_error("output open");
 Pipeline p(c,std::stoi(argv[8])!=0,wc);bool profile=std::stoi(argv[9])!=0;bool paced=std::stoi(argv[10])!=0;
 std::vector<double> blocks;uint64_t samples=0;double max_late=0;auto start=Clock::now();auto cpu_start=std::clock();
 for(int repeat=0;repeat<repeats;repeat++)for(size_t i=0;i<count;i+=chunk){size_t n=std::min(size_t(chunk),count-i);auto a=Clock::now();if(reduced)p.block_common(common_input.data()+i,n,output,profile);else p.block(input.data()+i,n,output,profile);auto b=Clock::now();blocks.push_back(std::chrono::duration<double>(b-a).count());samples+=n;if(paced){auto target=start+std::chrono::duration_cast<Clock::duration>(std::chrono::duration<double>(samples/rate));max_late=std::max(max_late,std::chrono::duration<double>(b-target).count());std::this_thread::sleep_until(target);}}
 double wall=std::chrono::duration<double>(Clock::now()-start).count();if(output)fclose(output);std::sort(blocks.begin(),blocks.end());
 rusage usage{};getrusage(RUSAGE_SELF,&usage);
 std::cerr<<"{\"cpu_seconds\":"<<double(std::clock()-cpu_start)/CLOCKS_PER_SEC<<",\"peak_rss_kib\":"<<usage.ru_maxrss<<",\"wall_seconds\":"<<wall<<",\"source_seconds\":"<<samples/rate<<",\"realtime_factor\":"<<(samples/rate)/wall<<",\"frames\":"<<p.outputs<<",\"checksum\":"<<p.checksum<<",\"common_seconds\":"<<p.common_s<<",\"left_seconds\":"<<p.left_s<<",\"right_seconds\":"<<p.right_s<<",\"block_p99_ms\":"<<blocks[std::min(blocks.size()-1,blocks.size()*99/100)]*1000<<",\"block_max_ms\":"<<blocks.back()*1000<<",\"max_lateness_ms\":"<<max_late*1000<<"}\n";
 return 0;}catch(const std::exception& e){std::cerr<<e.what()<<'\n';return 1;}}

#endif
