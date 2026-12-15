#include "../hps/digital_audio_timeline.hpp"
#include <fstream>
#include <iostream>
#include <stdexcept>
using namespace digital_audio;
static void check(bool b){if(!b)throw std::runtime_error("digital timeline test");}
int main(int argc,char**argv){
 check(argc==3);Timeline t;check(t.begin(1,0));std::ifstream f(argv[1]);uint64_t g,e,rf;int s,frac,good;unsigned anchors=0;
 while(f>>g>>e>>s>>rf>>frac>>good){check(t.push(g,e,s,rf,frac,good));anchors+=good;auto p=pcm_first(s);check(p.good&&p.frame+666==uint64_t(s)*588);}
 std::ifstream fields(argv[2]);unsigned mapped=0,missed=0;while(fields>>rf){auto a=t.field(1,0,rf),b=t.field(1,0,rf,true);check(a.good==b.good);if(a.good){check(b.frame==a.frame+1);mapped++;std::cout<<rf<<" "<<a.frame<<"\n";}else missed++;}
 check(mapped>10);check(!t.field(2,0,rf).good);check(!t.field(1,1,rf).good);check(!t.field(1,0,0).good);check(!t.field(1,0,UINT64_MAX).good);
 Timeline nominal;check(nominal.begin(1,7));check(nominal.push(1,7,300,100000000,0,true));check(nominal.push(1,7,303,101600000,0,true));
 check(nominal.field(1,7,100800000).frame==301*588+294+60);
 check(!nominal.push(1,7,302,101000000,0,true)&&nominal.fault());check(nominal.begin(2,8));check(!nominal.field(2,8,100800000).good);
 for(int gap:{5,1}){Timeline bad;check(bad.begin(1,1));check(bad.push(1,1,10,1000,0,true));check(bad.push(1,1,10+gap,1001,0,true));check(!bad.field(1,1,1000).good);}
 check(!pcm_first(-1).good&&!pcm_first(0).good&&pcm_first(2).frame==510);
 std::cout<<"PASS DIGITAL_TIMELINE qualified="<<anchors<<" mapped="<<mapped<<" unsupported="<<missed<<"\n";
}
