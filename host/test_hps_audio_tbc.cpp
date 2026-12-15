#include "../hps/audio_tbc.hpp"
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <vector>
using namespace audio_tbc;
int main(int argc,char**argv){try{
 if(argc!=2)throw std::runtime_error("fixture directory required");std::string root=argv[1];
 std::ifstream m(root+"/map.txt");uint64_t origin,frame,at,bt,ar,br,fr,integer;unsigned ap,bp,g,fg,fraction,eg,ee;size_t maps=0;
 while(m>>origin>>frame>>at>>bt>>ar>>br>>ap>>bp>>g>>fg>>fr>>integer>>fraction>>eg>>ee){
  Anchor a{at,ar,7,uint8_t(ap),bool(g)},b{bt,br,7,uint8_t(bp),bool(g)};
  auto p=map(origin,7,frame,a,b,fg,fr,7);
  if(p.integer!=integer||p.fraction!=fraction||p.good!=bool(eg)||p.estimated!=bool(ee))throw std::runtime_error("map mismatch "+std::to_string(maps));
  a.epoch=6;if(map(origin,7,frame,a,b,fg,fr,7).good)throw std::runtime_error("stale epoch");maps++;
 }
 if(!m.eof()||maps!=7488)throw std::runtime_error("map count");
 Coefficients table{};std::ifstream c(root+"/coeff.txt");for(auto& phase:table)for(auto& order:phase)for(auto& v:order)if(!(c>>v))throw std::runtime_error("coeff");
 std::ifstream f(root+"/pcm.txt");std::vector<PCM> pcm;int l,r;unsigned good;
 while(f>>l>>r>>good)pcm.push_back({int16_t(l),int16_t(r),uint8_t(good)});
 if(!f.eof()||pcm.size()!=12000)throw std::runtime_error("pcm");
 std::ifstream q(root+"/resample.txt");uint64_t first;size_t checks=0;
 while(q>>first>>integer>>fraction>>g>>l>>r>>good){
  auto p=resample(table,pcm.data(),pcm.size(),first,{integer,fraction,bool(g),false});
  if(p.left!=l||p.right!=r||p.good!=good)throw std::runtime_error("resample mismatch "+std::to_string(checks));checks++;
 }
 if(!q.eof()||checks!=6000)throw std::runtime_error("resample count");
 auto silent=[&](size_t n,uint64_t first,Position p){auto v=resample(table,pcm.data(),n,first,p);if(v.left||v.right||v.good)throw std::runtime_error("unsupported position not silent");};
 silent(0,0,{31,0,true,false});silent(63,0,{31,0,true,false});
 silent(pcm.size(),0,{30,0,true,false});silent(pcm.size(),0,{11968,0,true,false});
 silent(pcm.size(),100,{99,0,true,false});silent(pcm.size(),0,{100,1u<<20,true,false});
 silent(pcm.size(),0,{UINT64_MAX,0,true,false});silent(pcm.size(),0,{100,0,false,false});
 Anchor va{0,100000,7,0,true},vb{20592,130507,7,0,true};
 if(map(0,7,1,va,vb,true,101000,6).good)throw std::runtime_error("stale field bridge");
 std::cout<<"PASS maps="<<maps<<" stale="<<maps<<" resamples="<<checks<<"\n";return 0;
 }catch(const std::exception&e){std::cerr<<e.what()<<"\n";return 1;}}
