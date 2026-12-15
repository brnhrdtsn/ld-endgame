#include "../hps/analog_audio_timeline.hpp"
#include <cassert>
#include <iostream>
int main(){
 audio_tbc::Coefficients coeff{};analog_timeline::Timeline t(coeff);
 constexpr uint64_t expected[]={1,4,7,10,13,16,20,23,26,29};
 assert(t.begin(7,100000));assert(t.edge(7,100000,0));
 for(uint64_t k=0;k<10;k++){
  assert(t.field(7,100000+k*2542+1000));
  assert(t.edge(7,100000+(k+1)*2542,0));
  assert(t.mapping_count()==k+1);analog_timeline::Mapping m;
  assert(t.mapping_at(k,m));assert(m.epoch==7&&m.field==k&&m.rf==101000+k*2542&&m.frame==expected[k]);
  auto even=t.displayed(7,m.rf,false),odd=t.displayed(7,m.rf,true);
  assert(even.good&&odd.good&&even.frame==m.frame+65&&odd.frame==m.frame+66);
 }
 analog_timeline::Mapping absent{99,98,97,96};
 assert(!t.mapping_at(0,absent)&&!t.mapping_at(1,absent)&&!t.mapping_at(10,absent));
 assert(absent.epoch==99&&absent.rf==98&&absent.field==97&&absent.frame==96);
 for(uint64_t k=2;k<10;k++){assert(t.mapping_at(k,absent));assert(absent.frame==expected[k]);}
 assert(t.begin(8,200000));assert(t.mapping_count()==0&&!t.mapping_at(9,absent));
 assert(t.edge(8,200000,0));assert(!t.edge(7,202542,0));assert(t.fault()&&t.mapping_count()==0&&!t.mapping_at(0,absent));
 std::cout<<"PASS HPS_FIELD_MAP_EXPORT fields=10 retained=8 stale_reset_fault=1\n";
}
