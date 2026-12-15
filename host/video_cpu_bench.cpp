// CPU feasibility implementation of the existing fixed-point Python oracles.
// No FPGA access. C++20 gives defined arithmetic right shift of signed values.
#include <algorithm>
#include <array>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <numeric>
#include <sched.h>
#include <stdexcept>
#include <string>
#include <thread>
#include <time.h>
#include <vector>
#include "coefficients.h"
#if defined(__aarch64__) && !defined(VIDEO_SCALAR)
#include <arm_neon.h>
#endif
constexpr int W=910,H=263,N=W*H;
constexpr int ANG[]={8192,4836,2555,1297,651,326,163,81,41,20,10,5,3,1,1,0};
using Clock=std::chrono::steady_clock;
double seconds(Clock::time_point a,Clock::time_point b){return std::chrono::duration<double>(b-a).count();}
int wrap(int x){return int(uint32_t(x+32768)&65535)-32768;}
int phase(int64_t x,int64_t y){int z=0;if(x<0){x=-x;y=-y;z=-32768;}for(int j=0;j<16;j++){auto a=x,b=y;if(y>=0){x=a+(b>>j);y=b-(a>>j);z=wrap(z+ANG[j]);}else{x=a-(b>>j);y=b+(a>>j);z=wrap(z-ANG[j]);}}return z;}
std::array<int32_t,2> oscillator(int z){int sign=1;z=wrap(z);if(z>16384){z-=32768;sign=-1;}else if(z< -16384){z+=32768;sign=-1;}int64_t x=636751,y=0;for(int j=0;j<16;j++){auto a=x,b=y;if(z>=0){x=a-(b>>j);y=b+(a>>j);z-=ANG[j];}else{x=a+(b>>j);y=b-(a>>j);z+=ANG[j];}}return {int32_t(std::clamp((sign*y+8)>>4,int64_t(-65536),int64_t(65536))),int32_t(std::clamp((sign*x+8)>>4,int64_t(-65536),int64_t(65536)))};}
struct Field{std::vector<int32_t>x;std::vector<uint8_t>g,p;Field():x(N),g(N),p(H){}};
struct Work{
 std::vector<int32_t>x,h,low,y,c,mu,mv,u,v,diff;
 std::vector<uint8_t>valid,color,rgb,shuttle;
 double comb_seconds=0,color_seconds=0,pack_seconds=0;
 std::array<uint8_t,H>whole,burst;
 Work():x(N),h(N),low(N),y(N),c(N),mu(N),mv(N),u(N),v(N),diff(N),valid(N),color(N),rgb(720*480*3),shuttle(720*480*3){}
};
// Symmetric integer FIR. Addition stays wide; paired input bounds are <2^31.
template<int T> void fir(const std::vector<int32_t>&src,const int64_t*k,std::vector<int32_t>&dst){
 constexpr int R=T/2;
 for(int row=0;row<H;row++){const int32_t*s=src.data()+row*W;int32_t*d=dst.data()+row*W;
  auto scalar=[&](int x){
   int64_t acc=int64_t(s[x])*k[R];
   for(int j=0;j<R;j++){int a=x-R+j,b=x+R-j;int32_t av=a>=0?s[a]:0,bv=b<W?s[b]:0;acc+=(int64_t(av)+bv)*k[j];}
   d[x]=int32_t((acc+65536)>>17);
  };
  int x=0;
#if defined(__aarch64__) && !defined(VIDEO_SCALAR)
  for(;x<R;x++)scalar(x);
  for(;x+3<W-R;x+=4){
   int32x4_t center=vld1q_s32(s+x);
   int64x2_t lo=vmull_n_s32(vget_low_s32(center),int32_t(k[R]));
   int64x2_t hi=vmull_n_s32(vget_high_s32(center),int32_t(k[R]));
   for(int j=0;j<R;j++){
    int32x4_t pair=vaddq_s32(vld1q_s32(s+x-R+j),vld1q_s32(s+x+R-j));
    lo=vmlal_n_s32(lo,vget_low_s32(pair),int32_t(k[j]));
    hi=vmlal_n_s32(hi,vget_high_s32(pair),int32_t(k[j]));
   }
   lo=vaddq_s64(lo,vdupq_n_s64(65536));hi=vaddq_s64(hi,vdupq_n_s64(65536));
   vst1q_s32(d+x,vcombine_s32(vshrn_n_s64(lo,17),vshrn_n_s64(hi,17)));
  }
#endif
  for(;x<W;x++)scalar(x);
 }
}
void support(const std::vector<uint8_t>&in,std::vector<uint8_t>&out){
 for(int r=0;r<H;r++){int sum=0;for(int x=0;x<W;x++){sum+=in[r*W+x];if(x>=33)sum-=in[r*W+x-33];if(x>=32)out[r*W+x-16]=sum==33;}for(int x=0;x<16;x++){out[r*W+x]=0;out[r*W+W-1-x]=0;}}
}
std::array<int64_t,3> matrix_scalar(int32_t y,int32_t u,int32_t v,bool good,bool color){
 int64_t yy=good?y:0,uu=color?u:0,vv=color?v:0;
 int64_t base=(yy-30720)*M[0];
 return {(base+vv*M[1]+524288)>>20,(base+vv*M[3]+uu*M[4]+524288)>>20,(base+uu*M[2]+524288)>>20};
}
uint8_t quantize_scalar(int64_t value){return uint8_t(std::clamp((value*255+32768)>>16,int64_t(0),int64_t(255)));}
#if defined(__aarch64__) && !defined(VIDEO_SCALAR)
struct Matrix4 {int64x2_t r0,r1,g0,g1,b0,b1;};
Matrix4 matrix4(int32x4_t y,int32x4_t u,int32x4_t v,uint32x4_t good,uint32x4_t color){
 y=vandq_s32(y,vreinterpretq_s32_u32(good));u=vandq_s32(u,vreinterpretq_s32_u32(color));v=vandq_s32(v,vreinterpretq_s32_u32(color));
 // Subtract black after widening, so even INT32_MIN inputs cannot wrap.
 auto offset=vdupq_n_s64(524288-30720*M[0]);
 auto a=vaddq_s64(vmull_n_s32(vget_low_s32(y),int32_t(M[0])),offset);
 auto b=vaddq_s64(vmull_n_s32(vget_high_s32(y),int32_t(M[0])),offset);
 return {vshrq_n_s64(vmlal_n_s32(a,vget_low_s32(v),int32_t(M[1])),20),
  vshrq_n_s64(vmlal_n_s32(b,vget_high_s32(v),int32_t(M[1])),20),
  vshrq_n_s64(vmlal_n_s32(vmlal_n_s32(a,vget_low_s32(v),int32_t(M[3])),vget_low_s32(u),int32_t(M[4])),20),
  vshrq_n_s64(vmlal_n_s32(vmlal_n_s32(b,vget_high_s32(v),int32_t(M[3])),vget_high_s32(u),int32_t(M[4])),20),
  vshrq_n_s64(vmlal_n_s32(a,vget_low_s32(u),int32_t(M[2])),20),
  vshrq_n_s64(vmlal_n_s32(b,vget_high_s32(u),int32_t(M[2])),20)};
}
uint16x4_t quantize4(int64x2_t lo,int64x2_t hi){
 // Clamp before multiply: exact equivalence to scalar round-and-clip, with no
 // 64-bit SIMD multiplier and no premature narrowing of unclipped RGB values.
 auto q=vminq_u32(vcombine_u32(vqmovun_s64(lo),vqmovun_s64(hi)),vdupq_n_u32(65536));
 return vmovn_u32(vshrq_n_u32(vaddq_u32(vmulq_n_u32(q,255),vdupq_n_u32(32768)),16));
}
uint8x8x3_t pack8(const Matrix4&a,const Matrix4&b){
 return {{vmovn_u16(vcombine_u16(quantize4(a.r0,a.r1),quantize4(b.r0,b.r1))),
  vmovn_u16(vcombine_u16(quantize4(a.g0,a.g1),quantize4(b.g0,b.g1))),
  vmovn_u16(vcombine_u16(quantize4(a.b0,a.b1),quantize4(b.b0,b.b1)))}};
}
void matrix_selftest(){
 uint32_t rng=0x1a2b3c4d;auto random=[&](){rng^=rng<<13;rng^=rng>>17;rng^=rng<<5;return int32_t(rng);};
 for(int batch=0;batch<131072;batch++){
  int32_t y[8],u[8],v[8];uint32_t good[8],color[8];
  for(int k=0;k<8;k++){y[k]=random();u[k]=random();v[k]=random();good[k]=((batch+k)&1)?~0u:0;color[k]=((batch+k)&2)?~0u:0;}
  Matrix4 a=matrix4(vld1q_s32(y),vld1q_s32(u),vld1q_s32(v),vld1q_u32(good),vld1q_u32(color));
  Matrix4 b=matrix4(vld1q_s32(y+4),vld1q_s32(u+4),vld1q_s32(v+4),vld1q_u32(good+4),vld1q_u32(color+4));
  int64_t rr[8],gg[8],bb[8];
  vst1q_s64(rr,a.r0);vst1q_s64(rr+2,a.r1);vst1q_s64(rr+4,b.r0);vst1q_s64(rr+6,b.r1);
  vst1q_s64(gg,a.g0);vst1q_s64(gg+2,a.g1);vst1q_s64(gg+4,b.g0);vst1q_s64(gg+6,b.g1);
  vst1q_s64(bb,a.b0);vst1q_s64(bb+2,a.b1);vst1q_s64(bb+4,b.b0);vst1q_s64(bb+6,b.b1);
  uint8_t pixels[24];vst3_u8(pixels,pack8(a,b));
  for(int k=0;k<8;k++){auto ref=matrix_scalar(y[k],u[k],v[k],good[k],color[k]);if(ref!=std::array<int64_t,3>{rr[k],gg[k],bb[k]})throw std::runtime_error("NEON matrix mismatch");for(int ch=0;ch<3;ch++)if(pixels[k*3+ch]!=quantize_scalar(ref[ch]))throw std::runtime_error("NEON packing mismatch");}
 }
 // Exhaust every value across both clipping boundaries and half-LSB thresholds.
 for(int64_t base=-131072;base<196608;base+=4){int64_t q[4]={base,base+1,base+2,base+3};uint16_t pixels[4];vst1_u16(pixels,quantize4(vld1q_s64(q),vld1q_s64(q+2)));for(int k=0;k<4;k++)if(pixels[k]!=quantize_scalar(q[k]))throw std::runtime_error("quantizer boundary mismatch");}
 std::cerr<<"PASS NEON_MATRIX pixels=1048576 quantizer=327680\n";
}
#endif
void decode(const Field&f,Work&w,std::vector<int64_t>*gold,bool copies){
 auto stage0=Clock::now();
 for(int i=0;i<N;i++)w.x[i]=f.g[i]?f.x[i]:0;
 for(int r=0;r<H;r++)w.whole[r]=std::all_of(f.g.begin()+r*W,f.g.begin()+(r+1)*W,[](uint8_t v){return v!=0;});
 fir<33>(w.x,B,w.h);fir<17>(w.x,L,w.low);support(f.g,w.valid);
 for(int i=0;i<N;i++)w.diff[i]=std::abs(w.low[i]-(i>=W?w.low[i-W]:0));
 for(int r=0;r<H;r++)for(int x=0;x<W;x++){
  int i=r*W+x;int64_t cost=0;for(int k=-4;k<=4;k++)if(x+k>=0&&x+k<W)cost+=w.diff[i+k];
  int64_t weight=std::clamp((int64_t(221184)-cost+18)/36,int64_t(0),int64_t(4096));
  if(!r||!f.p[r]||!w.whole[r]||!w.whole[r-1]||!w.valid[i])weight=0;
  w.c[i]=w.h[i]-int32_t((weight*(int64_t(w.h[i])+(r?w.h[i-W]:0))+4096)>>13);w.y[i]=w.x[i]-w.c[i];
 }
 auto stage1=Clock::now();
 for(int r=0;r<H;r++){
  int64_t a=0,b=0,dc=0,energy=0;bool good=true;
  for(int j=0;j<20;j++){int pos=r*W+84+j;int64_t v=f.x[pos];dc+=v;energy+=v*v;good&=w.valid[pos];if(j%4==1)a+=v;if(j%4==3)a-=v;if(j%4==0)b+=v;if(j%4==2)b-=v;}
  int64_t power=a*a+b*b;w.burst[r]=good&&power>=int64_t(327680)*327680&&80*energy<=9*power+4*dc*dc;
  auto sc=oscillator(phase(a,b));int32_t sn[]={sc[0],sc[1],-sc[0],-sc[1]},cs[]={sc[1],-sc[0],-sc[1],sc[0]};
  for(int x=0;x<W;x++){int i=r*W+x;int64_t c=w.valid[i]?w.c[i]:0;w.mu[i]=int32_t((-2*c*sn[x%4]+32768)>>16);w.mv[i]=int32_t((-2*c*cs[x%4]+32768)>>16);}
 }
 fir<33>(w.mu,K,w.u);fir<33>(w.mv,K,w.v);support(w.valid,w.color);
 auto stage2=Clock::now();
 if(gold)gold->resize(size_t(N)*7);
 for(int r=0;r<H;r++){
  int x=0;
#if defined(__aarch64__) && !defined(VIDEO_SCALAR)
  for(;x+7<W;x+=8){
   int i=r*W+x;auto valid16=vmovl_u8(vld1_u8(w.valid.data()+i));auto color16=vmovl_u8(vld1_u8(w.color.data()+i));
   auto good0=vcgtq_u32(vmovl_u16(vget_low_u16(valid16)),vdupq_n_u32(0)),good1=vcgtq_u32(vmovl_u16(vget_high_u16(valid16)),vdupq_n_u32(0));
   auto mask=vdupq_n_u32(w.burst[r]?~0u:0);
   auto color0=vandq_u32(mask,vcgtq_u32(vmovl_u16(vget_low_u16(color16)),vdupq_n_u32(0))),color1=vandq_u32(mask,vcgtq_u32(vmovl_u16(vget_high_u16(color16)),vdupq_n_u32(0)));
   Matrix4 a=matrix4(vld1q_s32(w.y.data()+i),vld1q_s32(w.u.data()+i),vld1q_s32(w.v.data()+i),good0,color0);
   Matrix4 b=matrix4(vld1q_s32(w.y.data()+i+4),vld1q_s32(w.u.data()+i+4),vld1q_s32(w.v.data()+i+4),good1,color1);
   if(gold){
    int64_t rr[8],gg[8],bb[8];
    vst1q_s64(rr,a.r0);vst1q_s64(rr+2,a.r1);vst1q_s64(rr+4,b.r0);vst1q_s64(rr+6,b.r1);
    vst1q_s64(gg,a.g0);vst1q_s64(gg+2,a.g1);vst1q_s64(gg+4,b.g0);vst1q_s64(gg+6,b.g1);
    vst1q_s64(bb,a.b0);vst1q_s64(bb+2,a.b1);vst1q_s64(bb+4,b.b0);vst1q_s64(bb+6,b.b1);
    for(int k=0;k<8;k++){auto*p=gold->data()+size_t(i+k)*7;p[0]=w.y[i+k];p[1]=w.c[i+k];p[2]=rr[k];p[3]=gg[k];p[4]=bb[k];p[5]=w.valid[i+k];p[6]=w.color[i+k]&&w.burst[r];}
   }
   // Crop edges152/872 and width720 align with eight-pixel vector stores.
   if(r>=20&&r<260&&x>=152&&x<872){size_t pos=(size_t(r-20)*2*720+x-152)*3;auto rgb=pack8(a,b);vst3_u8(w.rgb.data()+pos,rgb);vst3_u8(w.rgb.data()+pos+720*3,rgb);}
  }
#endif
  for(;x<W;x++){
   int i=r*W+x;bool color=w.color[i]&&w.burst[r];auto rgb=matrix_scalar(w.y[i],w.u[i],w.v[i],w.valid[i],color);
   if(gold){auto*p=gold->data()+size_t(i)*7;p[0]=w.y[i];p[1]=w.c[i];p[2]=rgb[0];p[3]=rgb[1];p[4]=rgb[2];p[5]=w.valid[i];p[6]=color;}
   if(r>=20&&r<260&&x>=152&&x<872){size_t pos=(size_t(r-20)*2*720+x-152)*3;uint8_t pixel[]={quantize_scalar(rgb[0]),quantize_scalar(rgb[1]),quantize_scalar(rgb[2])};std::memcpy(w.rgb.data()+pos,pixel,3);std::memcpy(w.rgb.data()+pos+720*3,pixel,3);}
  }
 }
 if(copies)std::memcpy(w.shuttle.data(),w.rgb.data(),w.rgb.size());
 auto stage3=Clock::now();w.comb_seconds+=seconds(stage0,stage1);w.color_seconds+=seconds(stage1,stage2);w.pack_seconds+=seconds(stage2,stage3);
}
std::vector<Field> load(const char*name){std::ifstream f(name,std::ios::binary);if(!f)throw std::runtime_error("input open");std::vector<Field>v;for(;;){Field a;f.read(reinterpret_cast<char*>(a.x.data()),N*4);if(f.gcount()==0)break;if(f.gcount()!=N*4)throw std::runtime_error("truncated input");f.read(reinterpret_cast<char*>(a.g.data()),N);f.read(reinterpret_cast<char*>(a.p.data()),H);if(!f)throw std::runtime_error("truncated input");for(auto x:a.x)if(x<-(1<<23)||x>=(1<<23))throw std::runtime_error("input bound");v.push_back(std::move(a));}if(v.empty())throw std::runtime_error("empty input");return v;}
double cpu(){timespec t;clock_gettime(CLOCK_PROCESS_CPUTIME_ID,&t);return t.tv_sec+t.tv_nsec*1e-9;}
int main(int argc,char**argv){try{
 if(argc<4)throw std::runtime_error("input verify output OR input bench output cpu-list jobs copies");
 auto fields=load(argv[1]);
 if(std::string(argv[2])=="verify"||std::string(argv[2])=="verify_rgb"){
#if defined(__aarch64__) && !defined(VIDEO_SCALAR)
 matrix_selftest();
#endif
 Work w;std::vector<int64_t>g;std::ofstream o(argv[3],std::ios::binary);for(auto&f:fields){if(std::string(argv[2])=="verify_rgb"){decode(f,w,nullptr,false);o.write(reinterpret_cast<char*>(w.rgb.data()),std::streamsize(w.rgb.size()));}else{decode(f,w,&g,false);o.write(reinterpret_cast<char*>(g.data()),std::streamsize(g.size()*8));}}if(!o)throw std::runtime_error("output write");std::cerr<<"verified-output fields="<<fields.size()<<"\n";return 0;}
 if(argc!=7)throw std::runtime_error("bench args");
 std::vector<int>cpus;std::string list=argv[4];for(size_t pos=0;pos<list.size();){size_t end=list.find(',',pos);cpus.push_back(std::stoi(list.substr(pos,end-pos)));if(end==std::string::npos)break;pos=end+1;}
 int jobs=std::stoi(argv[5]);bool copies=std::stoi(argv[6])!=0;if(jobs<8||jobs>4096||cpus.empty()||cpus.size()>4)throw std::runtime_error("bounds");
 std::vector<double>latency(jobs);std::vector<uint64_t>sums(cpus.size());std::vector<double>comb(cpus.size()),color(cpus.size()),pack(cpus.size());std::atomic<int>next{0};std::atomic<bool>go{false};std::atomic<int>ready_count{0};std::vector<std::thread>threads;
 for(size_t id=0;id<cpus.size();id++)threads.emplace_back([&,id]{cpu_set_t set;CPU_ZERO(&set);CPU_SET(cpus[id],&set);if(sched_setaffinity(0,sizeof(set),&set)!=0)std::abort();Work w;decode(fields[id%fields.size()],w,nullptr,copies);w.comb_seconds=w.color_seconds=w.pack_seconds=0;ready_count++;while(!go.load())std::this_thread::yield();for(;;){int n=next++;if(n>=jobs)break;auto a=Clock::now();decode(fields[n%fields.size()],w,nullptr,copies);auto b=Clock::now();latency[n]=seconds(a,b);sums[id]+=w.rgb[size_t(n*97)%w.rgb.size()];}comb[id]=w.comb_seconds;color[id]=w.color_seconds;pack[id]=w.pack_seconds;});
 while(ready_count.load()!=int(cpus.size())){std::this_thread::yield();}
 double c0=cpu();auto a=Clock::now();go=true;for(auto&t:threads)t.join();auto b=Clock::now();double c1=cpu();std::sort(latency.begin(),latency.end());double wall=seconds(a,b);
 std::ofstream o(argv[3]);o<<"{\"jobs\":"<<jobs<<",\"threads\":"<<cpus.size()<<",\"wall_seconds\":"<<wall<<",\"cpu_seconds\":"<<c1-c0<<",\"fields_per_second\":"<<jobs/wall<<",\"realtime_factor\":"<<(jobs/wall)/(60000.0/1001)<<",\"field_median_ms\":"<<latency[jobs/2]*1000<<",\"field_p95_ms\":"<<latency[size_t(jobs*.95)]*1000<<",\"field_max_ms\":"<<latency.back()*1000<<",\"comb_ms_per_field\":"<<std::accumulate(comb.begin(),comb.end(),0.0)/jobs*1000<<",\"color_filter_ms_per_field\":"<<std::accumulate(color.begin(),color.end(),0.0)/jobs*1000<<",\"matrix_bob_ms_per_field\":"<<std::accumulate(pack.begin(),pack.end(),0.0)/jobs*1000<<",\"rgb_copy\":"<<(copies?"true":"false")<<",\"checksum\":"<<std::accumulate(sums.begin(),sums.end(),uint64_t(0))<<"}\n";
 if(!o)throw std::runtime_error("result write");
 return 0;
 }catch(const std::exception&e){std::cerr<<e.what()<<"\n";return 1;}}
