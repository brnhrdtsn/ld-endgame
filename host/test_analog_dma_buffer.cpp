#include "analog_dma_buffer.hpp"
#include <cstring>
#include <iostream>
#include <cassert>
int main(){
 for(unsigned poll:{20u,200u}){
 uint64_t produced=0;AnalogDmaBuffer q([&](unsigned char* p){if(produced==4096)return 0;for(size_t i=0;i<16384/8;i++){uint64_t v=produced*2048+i;std::memcpy(p+i*8,&v,8);}produced++;return 16384;},poll);
 std::this_thread::sleep_for(std::chrono::milliseconds(30));
 for(uint64_t n=0;n<4096;n++){auto p=q.next();assert(p);for(size_t i=0;i<2048;i++){uint64_t v;std::memcpy(&v,p+i*8,8);assert(v==n*2048+i);}q.release();if(n%200==0)std::this_thread::sleep_for(std::chrono::milliseconds(2));}
 assert(!q.next());q.join();assert(q.high_water==128);
 {AnalogDmaBuffer bad([](unsigned char*)->int{throw std::runtime_error("injected");});bool failed=false;try{bad.next();}catch(const std::runtime_error&){failed=true;}assert(failed);}
 {AnalogDmaBuffer short_block([](unsigned char*){return 1;});bool failed=false;try{short_block.next();}catch(const std::runtime_error&){failed=true;}assert(failed);}
 {AnalogDmaBuffer cancelled([](unsigned char*){return -1;});}
 {AnalogDmaBuffer full([](unsigned char*){return 16384;});std::this_thread::sleep_for(std::chrono::milliseconds(10));}
 }
 std::cout<<"PASS SPSC 8192 blocks at 20/200us, full/wrap/order/error/short/cancel\n";
}
