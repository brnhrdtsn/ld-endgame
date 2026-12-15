// Bounded copied-block SPSC queue. Source must be nonblocking and return -1 to retry.
#pragma once
#include <array>
#include <algorithm>
#include <cstdint>
#include <atomic>
#include <chrono>
#include <exception>
#include <functional>
#include <thread>
#include <vector>
#include <stdexcept>
class AnalogDmaBuffer {
 static constexpr size_t capacity=128,bytes=16384;
 std::vector<std::array<unsigned char,bytes>> slots{capacity};
 alignas(64) std::atomic<uint64_t> written{0};
 alignas(64) std::atomic<uint64_t> released{0};
 std::atomic<bool> done{false};std::exception_ptr error;
 public:
 uint64_t high_water=0; // Written by producer; inspect only after join.
 private:
 std::jthread worker;
 public:
 template<class Source> explicit AnalogDmaBuffer(Source source,unsigned poll_us=20):worker([this,source,poll_us](std::stop_token stop) mutable {
  try {while(!stop.stop_requested()){
   auto w=written.load(std::memory_order_relaxed),r=released.load(std::memory_order_acquire);
   if(w-r==capacity){std::this_thread::sleep_for(std::chrono::microseconds(poll_us));continue;}
   int n=source(slots[w%capacity].data());if(!n)break;
   if(n<0){std::this_thread::sleep_for(std::chrono::microseconds(poll_us));continue;}
   if(n!=bytes)throw std::runtime_error("short DMA block");
   high_water=std::max(high_water,w+1-r);written.store(w+1,std::memory_order_release);
  }}catch(...){error=std::current_exception();}
  done.store(true,std::memory_order_release);
 }){}
 ~AnalogDmaBuffer(){worker.request_stop();if(worker.joinable())worker.join();}
 // Pointer remains owned by consumer until release(); one consumer only.
 const unsigned char* next(){
  for(;;){
   const bool finished=done.load(std::memory_order_acquire);
   if(finished&&error)std::rethrow_exception(error);
   auto r=released.load(std::memory_order_relaxed);
   if(r<written.load(std::memory_order_acquire))return slots[r%capacity].data();
   if(finished)return nullptr;
   std::this_thread::sleep_for(std::chrono::microseconds(20));
  }
 }
 uint64_t queued() const {auto r=released.load(std::memory_order_acquire);return written.load(std::memory_order_acquire)-r;}
 void release(){released.fetch_add(1,std::memory_order_release);}
 void join(){if(worker.joinable())worker.join();}
};
