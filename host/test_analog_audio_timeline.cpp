#include "../hps/analog_audio_timeline.hpp"
#include <fstream>
#include <iostream>
#include <string>
#include <vector>
#include <stdexcept>
using namespace analog_timeline;
struct Expected {unsigned l,r,g,e;};
int main(int argc,char**argv){try{
 if(argc!=4)return 2;std::string root=argv[1];audio_tbc::Coefficients coeff{};std::ifstream cf(argv[2]);
 for(auto&p:coeff)for(auto&o:p)for(auto&c:o)if(!(cf>>c))throw std::runtime_error("coeff");
 std::ifstream cases(root+"/cases.txt");std::string name;uint64_t origin,events,frames,last_cycle,total=0;
 while(cases>>name>>origin>>events>>frames>>last_cycle){
  Timeline timeline(coeff);if(!timeline.begin(7,origin))return 3;
  std::ifstream f(root+"/"+name+"/events.txt"),g(root+"/"+name+"/expected.txt");std::vector<Expected> gold;Expected v;while(g>>v.l>>v.r>>v.g>>v.e)gold.push_back(v);
  uint64_t cycle,type,index,a,b,good,received=0,seen=0;
  while(f>>cycle>>type>>index>>a>>b>>good){seen++;bool ok=false;
   if(type==0)ok=timeline.pcm(7,index,{int16_t(a),int16_t(b),uint8_t(good)});
   if(type==1)ok=timeline.edge(7,index,uint8_t(a));
   if(type==2)ok=timeline.field(7,index);
   if(!ok)throw std::runtime_error("event rejected "+name);
   Output o;while(timeline.produce(o)){
    if(received>=gold.size())throw std::runtime_error("extra frame "+name);auto x=gold[received];
    if(o.epoch!=7||o.frame!=received||uint16_t(o.pcm.left)!=x.l||uint16_t(o.pcm.right)!=x.r||o.pcm.good!=x.g||o.estimated!=bool(x.e))throw std::runtime_error("PCM mismatch "+name+" "+std::to_string(received));received++;
   }
  }
  if(!f.eof()||seen!=events||received!=frames||timeline.fault()||timeline.expired)throw std::runtime_error("counts/fault "+name);
  std::cout<<"PASS "<<name<<" frames="<<received<<" anchor_peak="<<timeline.anchor_peak<<" unsupported="<<timeline.unsupported<<"\n";total+=received;
 }
 if(total!=7135)throw std::runtime_error("total");
 std::ifstream inv(argv[3]);uint64_t rf,ar,ap,br,bp,at,bt,q,bounds,policy,expected;unsigned mapped=0;
 while(inv>>rf>>ar>>ap>>br>>bp>>at>>bt>>q>>bounds>>policy>>expected){auto x=field_time({at,ar,7,uint8_t(ap),bool(q)},{bt,br,7,uint8_t(bp),bool(q)},rf);if(x.good!=bool(policy)||(x.good&&x.frame!=expected))throw std::runtime_error("inverse mismatch");mapped++;}
 if(mapped!=1520||!inv.eof())throw std::runtime_error("inverse count");
 Timeline t(coeff);t.begin(1,0);if(t.pcm(2,0,{})||!t.fault())return 4;if(t.begin(1,0)||!t.begin(2,0))return 5;
 if(t.pcm(2,1,{})||!t.fault())return 6;t.begin(3,0);t.edge(3,10000,0);if(t.edge(3,9999,0)||!t.fault())return 7;
 t.begin(4,0);t.edge(4,10000,0);for(unsigned i=1;i<=64;i++)if(!t.edge(4,10000+2542*i,0))return 8;
 if(t.edge(4,10000+2542*65,0)||!t.fault())return 9;
 t.begin(5,0);t.discontinuity();Output unused;if(t.produce(unused)||t.displayed(5,0,0).good)return 10;
 // Exercise qualified field history, parity, repeats and expiry without any hardware.
 t.begin(6,0);t.edge(6,10000,0);
 for(unsigned i=1;i<=10;i++){t.field(6,10000+2542*(i-1)+100);t.edge(6,10000+2542*i,0);}
 if(t.displayed(6,10100,0).good)throw std::runtime_error("old field retained");
 auto even=t.displayed(6,10000+2542*9+100,0),odd=t.displayed(6,10000+2542*9+100,1),repeat=t.displayed(6,10000+2542*9+100,0);
 if(!even.good||!odd.good||odd.frame!=even.frame+1||even.field!=9||repeat.frame!=even.frame||t.displayed(5,10000+2542*9+100,0).good)throw std::runtime_error("display mapping");
 t.begin(7,0);if(t.displayed(7,10000+2542*9+100,0).good)throw std::runtime_error("stale history");
 Display d;audio_timing::Event ev{7,0,0,0x3b,10000,9900,0};if(!t.timing(ev,d))return 11;
 ev.edge_rf=12542;ev.field_rf=10100;ev.sequence++;if(!t.timing(ev,d))return 12;
 ev.flags=4;ev.display_rf=10100;ev.sequence++;if(!t.timing(ev,d)||!d.good)throw std::runtime_error("combined event mapping");
 t.begin(8,0);t.edge(8,10000,0);t.edge(8,12542,0);
 for(unsigned i=0;i<400;i++)if(!t.pcm(8,i,{123,456,3}))return 13;
 Output expired;if(!t.produce(expired)||expired.pcm.good||expired.pcm.left||expired.pcm.right||t.expired!=1)throw std::runtime_error("expired PCM not silent");
 std::cout<<"PASS ANALOG_AUDIO_TIMELINE total="<<total<<" inverse="<<mapped<<" restart/gap/overflow/discontinuity\n";
 }catch(const std::exception&e){std::cerr<<e.what()<<"\n";return 1;}}
