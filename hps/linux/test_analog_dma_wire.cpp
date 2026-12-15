// SPDX-License-Identifier: GPL-2.0-only
#include <cassert>
#include <cstdio>
#include <fstream>
#include <iterator>
#include "analog_dma_core.h"
#include "../analog_block.hpp"
struct Fake {an_u32 r[20]{};};
static an_u32 rd(void *p,unsigned w){return static_cast<Fake*>(p)->r[w];}
static void wr(void *p,unsigned w,an_u32 v){auto &f=*static_cast<Fake*>(p);if(w==1){if(v==1){f.r[9]=f.r[3];f.r[10]=f.r[4];f.r[1]=3;f.r[12]=1;}else f.r[1]&=~2u;}else f.r[w]=v;}
int main(int argc,char **argv){
 unsigned blocks=0;size_t samples=0;
 for(int arg=1;arg<argc;arg++){
  std::ifstream input(argv[arg],std::ios::binary);assert(input);
  std::vector<unsigned char> bytes{std::istreambuf_iterator<char>(input),{}};
  assert(bytes.size()%AN_BYTES==0);if(bytes.empty())continue;
  Fake f;an_core c{};c.ctx=&f;c.rd=rd;c.wr=wr;f.r[0]=0x31444e41;f.r[15]=0x10001;f.r[7]=AN_BYTES;f.r[8]=64;f.r[1]=4;
  auto session=an_le(bytes.data()+8,8),epoch=an_le(bytes.data()+24,8),origin=an_le(bytes.data()+40,8);
  assert(an_start(&c,0x100000,session,epoch,origin)==0);assert(an_ready(&c)==0);
  analog_wire::Reader reader;reader.begin(session,epoch,origin);std::vector<uint32_t> output;
  for(size_t offset=0;offset<bytes.size();offset+=AN_BYTES){
   ++f.r[5];assert(an_available(&c)==1);auto p=bytes.data()+offset;int last=an_header(&c,p);assert(last>=0);
   assert(reader.accept(p,AN_BYTES,output));samples+=output.size();assert(an_commit(&c,last)==0);blocks++;
  }
  assert(reader.ended && an_available(&c)==0);
  // A stale or corrupt header must not release a credit.
  for(unsigned field:{0u,4u,6u,8u,16u}){
   c.failed=0;c.started=1;c.ready=1;c.ended=0;c.consumed=0;f.r[1]=3;f.r[6]=0;f.r[5]=1;
   auto bad=bytes;bad[field]^=128;assert(an_header(&c,bad.data())==-EIO);assert(f.r[6]==0);
  }
 }
 assert(blocks==28 && samples==81005);
 std::printf("PASS analog DMA wire: %u blocks, %zu samples, full existing ANA1 validation\n",blocks,samples);
}
