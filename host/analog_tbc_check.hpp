// Test-only streaming TBC validator: synthetic nominal anchors, no live A/V claim.
#pragma once
#include "../hps/audio_tbc.hpp"
#include <fstream>
#include <vector>
#include <stdexcept>
#include <string>
struct AnalogTbcCheck {
 struct Expected{uint64_t q;int16_t l,r;uint32_t good;};
 audio_tbc::Coefficients coeff{};std::vector<Expected> expected;
 std::array<audio_tbc::PCM,512> ring{};uint64_t frames=0,corrected=0,checksum=0;
 explicit AnalogTbcCheck(const std::string& dir){
  std::ifstream cf(dir+"/coeff.txt");for(auto& p:coeff)for(auto& o:p)for(auto& c:o)if(!(cf>>c))throw std::runtime_error("TBC coeff");
  static_assert(sizeof(Expected)==16);std::ifstream f(dir+"/expected.bin",std::ios::binary|std::ios::ate);
  if(!f||f.tellg()!=479933*16)throw std::runtime_error("TBC expected size");
  expected.resize(479933);f.seekg(0);f.read(reinterpret_cast<char*>(expected.data()),479933*16);if(!f)throw std::runtime_error("TBC expected read");
 }
 void push(int16_t left,int16_t right,uint8_t good){
  ring[frames%256]=ring[frames%256+256]={left,right,good};frames++;
  while(corrected<expected.size()){
   uint64_t at=(corrected*1125/2)/1716*1716,bt=at+1716,ar=at*40*256/27,br=bt*40*256/27;
   audio_tbc::Anchor a{at,39900000+ar/256,7,uint8_t(ar%256),true},b{bt,39900000+br/256,7,uint8_t(br%256),true};
   auto p=audio_tbc::map(39900000,7,corrected,a,b);if(!p.good)throw std::runtime_error("TBC invalid map");
   if(p.integer+32>=frames)break;
   if(p.integer<31||frames-(p.integer-31)>256)throw std::runtime_error("TBC expired source");
   auto v=audio_tbc::resample(coeff,ring.data()+(p.integer-31)%256,64,p.integer-31,p);const auto& e=expected[corrected];
   if((p.integer<<20|p.fraction)!=e.q||v.left!=e.l||v.right!=e.r||v.good!=e.good)throw std::runtime_error("TBC mismatch");
   checksum=checksum*33+uint16_t(v.left)+uint16_t(v.right)+v.good;corrected++;
  }
 }
 void finish() const {if(frames!=480000||corrected!=479933||checksum!=6815759662364821267ULL)throw std::runtime_error("TBC incomplete");}
};
