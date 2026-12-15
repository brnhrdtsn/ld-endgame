// Optional bounded diagnostics. Flush only after all producers have joined.
#pragma once
#include <array>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <fstream>
#include <stdexcept>
class AudioStartupTrace {
 struct Row {const char* kind=nullptr;uint64_t ns=0,a=0,b=0,c=0,d=0;};
 std::array<Row,256> rows{};
 std::atomic<unsigned> count{0};
 public:
 void add(const char* kind,uint64_t a=0,uint64_t b=0,uint64_t c=0,uint64_t d=0){
  unsigned n=count.load(std::memory_order_relaxed);
  while(n<rows.size()&&!count.compare_exchange_weak(n,n+1,std::memory_order_relaxed)){}
  if(n>=rows.size())return;
  rows[n]={kind,uint64_t(std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now().time_since_epoch()).count()),a,b,c,d};
 }
 unsigned size()const{return count.load();}
 void save(const char* path)const{
  std::ofstream out(path);out<<"kind,hps_steady_ns,a,b,c,d\n";
  for(unsigned i=0;i<size();i++){const auto&r=rows[i];out<<r.kind<<','<<r.ns<<','<<r.a<<','<<r.b<<','<<r.c<<','<<r.d<<'\n';}
  out.flush();if(!out)throw std::runtime_error("startup trace write");
 }
};
