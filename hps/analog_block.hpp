// Fixed-block analog transport contract. No MMIO or cache-coherency claims.
#ifndef ENDGAME_ANALOG_BLOCK_HPP
#define ENDGAME_ANALOG_BLOCK_HPP
#include <algorithm>
#include <array>
#include <bit>
#include <cstring>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <stdexcept>
#include <vector>
namespace analog_wire {
constexpr size_t bytes=16384,header=64,samples=4080;
constexpr uint32_t magic=0x31414e41,format=0x00010010;
constexpr uint16_t first=1,last=2;
inline uint64_t get(const uint8_t* p,int n){uint64_t v=0;if constexpr(std::endian::native==std::endian::little)std::memcpy(&v,p,size_t(n));else for(int i=0;i<n;i++)v|=uint64_t(p[i])<<(8*i);return v;}
inline void put(uint8_t* p,uint64_t v,int n){if constexpr(std::endian::native==std::endian::little)std::memcpy(p,&v,size_t(n));else for(int i=0;i<n;i++)p[i]=uint8_t(v>>(8*i));}
inline uint64_t rf_position(uint64_t origin,uint64_t index){if(origin>UINT64_MAX-4||index>(UINT64_MAX-origin-4)/5)throw std::runtime_error("RF coordinate overflow");return origin+5*index+4;}
inline int64_t pcm_time_thirds(uint64_t origin,uint64_t frame){__int128 t=__int128(origin)*3+__int128(frame)*2500-87903;if(t<INT64_MIN||t>INT64_MAX)throw std::runtime_error("PCM coordinate overflow");return int64_t(t);}
inline int32_t signed_sample(uint32_t w){return int32_t((w&65535)^32768)-32768;}
inline void encode(uint8_t* p,const uint32_t* data,uint32_t count,uint64_t session,uint64_t epoch,uint64_t origin,uint64_t sequence,uint64_t index,bool end){
 if(!count||count>samples||(!end&&count!=samples))throw std::runtime_error("block count");
 std::fill(p,p+bytes,0);put(p,magic,4);put(p+4,1,2);put(p+6,(sequence==0?first:0)|(end?last:0),2);put(p+8,session,8);put(p+16,sequence,8);put(p+24,epoch,8);put(p+32,index,8);put(p+40,origin,8);put(p+48,count,4);put(p+52,format,4);put(p+56,rf_position(origin,index),8);
 for(uint32_t i=0;i<count;i++)put(p+header+4*i,data[i],4);
}
struct Reader {
 uint64_t session=0,epoch=0,origin=0,sequence=0,index=0;bool active=false,ended=false,fault=false;
 void begin(uint64_t s,uint64_t e,uint64_t o){if(active||!s||s<=session)throw std::runtime_error("restart needs quiescence and newer session");session=s;epoch=e;origin=o;sequence=index=0;ended=fault=false;active=true;}
 // Caller must first stop/drain transport and revoke any pending PCM publication.
 void quiesced(){active=false;}
 bool accept(const uint8_t* p,size_t size,std::vector<uint32_t>& output,bool append=false){
  if(!active||ended||fault)return false;
  auto fail=[&](){fault=true;return false;};
  if(size!=bytes||(append&&output.size()>samples))return fail();
  uint64_t flags=get(p+6,2),count=get(p+48,4);
  if(get(p,4)!=magic||get(p+4,2)!=1||(flags&~3)||get(p+52,4)!=format||get(p+8,8)!=session||get(p+16,8)!=sequence||get(p+24,8)!=epoch||get(p+32,8)!=index||get(p+40,8)!=origin||bool(flags&first)!=(sequence==0)||!count||count>samples||(!(flags&last)&&count!=samples)||sequence==UINT64_MAX||index>UINT64_MAX-count)return fail();
  try{if(get(p+56,8)!=rf_position(origin,index))return fail();(void)rf_position(origin,index+count-1);}catch(const std::exception&){return fail();}
  // Validate the whole block before modifying decoder input or protocol state.
  uint32_t invalid=0;for(size_t i=0;i<count;i++){uint32_t v=uint32_t(get(p+header+4*i,4));int32_t s=signed_sample(v);invalid|=(v&0xfffe0000)|uint32_t(uint32_t(s+27153)>54306);}if(invalid)return fail();
  for(size_t i=header+4*count;i<bytes;i++)if(p[i])return fail();
  size_t offset=append?output.size():0;output.resize(offset+size_t(count));if constexpr(std::endian::native==std::endian::little)std::memcpy(output.data()+offset,p+header,size_t(count)*4);else for(size_t i=0;i<count;i++)output[offset+i]=uint32_t(get(p+header+4*i,4));
  index+=count;sequence++;ended=flags&last;return true;
 }
};
}
#endif
