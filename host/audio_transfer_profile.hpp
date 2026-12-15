// Opt-in syscall profiling; no MMIO access or changes to transport semantics.
#pragma once
#include <array>
#include <atomic>
#include <chrono>
#include <ctime>
#include <cstdlib>
#include <cerrno>
#include <fstream>
class AudioTransferProfile {
 struct Counter {std::atomic<unsigned long long> calls{0},wall{0},cpu{0},bytes{0},errors{0};};
 std::array<Counter,6> counters;
 const char* path=std::getenv("ENDGAME_TRANSFER_PROFILE");
 static unsigned long long thread_ns(){timespec t{};clock_gettime(CLOCK_THREAD_CPUTIME_ID,&t);return t.tv_sec*1000000000ULL+t.tv_nsec;}
 public:
 static AudioTransferProfile& instance(){static AudioTransferProfile p;return p;}
 template<class F> auto call(unsigned kind,F f){
  if(!path)return f();
  const auto begin=std::chrono::steady_clock::now();auto cpu=thread_ns();
  auto result=f();int saved=errno;
  auto used=thread_ns()-cpu;auto elapsed=std::chrono::duration_cast<std::chrono::nanoseconds>(std::chrono::steady_clock::now()-begin).count();
  auto& c=counters.at(kind==1&&result<=0?5:kind);c.calls.fetch_add(1,std::memory_order_relaxed);c.wall.fetch_add(elapsed,std::memory_order_relaxed);c.cpu.fetch_add(used,std::memory_order_relaxed);
  if(result<0)c.errors.fetch_add(1,std::memory_order_relaxed);else if(kind)c.bytes.fetch_add(result,std::memory_order_relaxed);
  errno=saved;return result;
 }
 ~AudioTransferProfile(){if(!path)return;std::ofstream out(path);const char* names[]={"dma_status","dma_read","pcm_read","pcm_write","pcm_batch","dma_empty_or_error"};out<<"{\n";
  for(unsigned i=0;i<counters.size();++i){auto&c=counters[i];out<<"\""<<names[i]<<"\":{\"calls\":"<<c.calls.load()<<",\"wall_ns\":"<<c.wall.load()<<",\"cpu_ns\":"<<c.cpu.load()<<",\"bytes\":"<<c.bytes.load()<<",\"errors\":"<<c.errors.load()<<"}"<<(i+1<counters.size()?",\n":"\n}");}
 }
};
