#pragma once
#include <cstdint>
#include <charconv>
#include <cstring>
#include <stdexcept>
struct EfmPlaybackBudget {
 uint64_t samples,seconds,blocks;
 static EfmPlaybackBudget parse(const char* value){
  uint64_t n=600ULL*40000000;
  if(value){auto end=value+std::strlen(value);auto parsed=std::from_chars(value,end,n);if(parsed.ec!=std::errc{}||parsed.ptr!=end)throw std::runtime_error("invalid RF extent environment");}
  if(!n||n%16||n>7200ULL*40000000)throw std::runtime_error("RF extent outside two-hour bound");
  uint64_t duration=(n+39999999)/40000000;
  return {n,duration+120,(duration+1)*4096};
 }
};
