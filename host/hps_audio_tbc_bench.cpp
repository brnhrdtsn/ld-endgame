#define ENDGAME_ANALOG_LIBRARY
#include "hps_analog_bench.cpp"
#include "../hps/audio_tbc.hpp"
#include <cstring>
template<class T> std::vector<T> load(const std::string& path){std::ifstream f(path,std::ios::binary|std::ios::ate);auto n=f.tellg();if(!f||n<=0||n%sizeof(T)||n>64000000)throw std::runtime_error("input size");std::vector<T> v(size_t(n)/sizeof(T));f.seekg(0);f.read(reinterpret_cast<char*>(v.data()),n);if(!f)throw std::runtime_error("input read");return v;}
struct Expected{uint64_t q;int16_t l,r;uint32_t good;};static_assert(sizeof(Expected)==16);
int main(int argc,char**argv){try{
 if(argc!=5)throw std::runtime_error("usage: bench source_dir fixture_dir tbc paced");
 std::string src=argv[1],dir=argv[2];bool tbc=std::stoi(argv[3]),paced=std::stoi(argv[4]);
 auto common=load<uint32_t>(src+"/repeat.common");auto gold=load<Record>(src+"/repeat.pcm");auto expected=load<Expected>(dir+"/expected.bin");
 if(common.size()!=4000000||gold.size()!=480000||expected.size()!=479933)throw std::runtime_error("fixture counts");
 audio_tbc::Coefficients coeff{};std::ifstream cf(dir+"/coeff.txt");for(auto& p:coeff)for(auto& o:p)for(auto& c:o)if(!(cf>>c))throw std::runtime_error("coeff");
 Config config((src+"/coeff.bin").c_str());pin(2);Pipeline decoder(config,true,3);
 std::array<audio_tbc::PCM,512> ring{};uint64_t frames=0,corrected=0,samples=0,checksum=0;double max_service=0,max_late=0,tbc_seconds=0;std::vector<double> times;
 auto begin=Clock::now();auto cpu=std::clock();
 for(int repeat=0;repeat<40;repeat++)for(size_t off=0;off<2000000;off+=4080){
  size_t n=std::min(size_t(4080),2000000-off);auto start=Clock::now();decoder.block_common(common.data()+(repeat?2000000:0)+off,n,nullptr,false);
  for(size_t i=0;i<decoder.l.size();i++){
   auto l=decoder.l[i],r=decoder.r[i];Record v{l.v,r.v,uint32_t(l.good)|(uint32_t(r.good)<<1),int16_t(quant(l.v,16)),int16_t(quant(r.v,16))};
   if(frames>=gold.size()||memcmp(&v,&gold[frames],sizeof v))throw std::runtime_error("decoder mismatch");
   ring[frames%256]=ring[frames%256+256]={v.l16,v.r16,uint8_t(v.good)};frames++;
   if(tbc){auto ta=Clock::now();
    while(corrected<expected.size()){
     uint64_t at=(corrected*1125/2)/1716*1716,bt=at+1716,ar=at*40*256/27,br=bt*40*256/27;
     audio_tbc::Anchor a{at,39900000+ar/256,7,uint8_t(ar%256),true},b{bt,39900000+br/256,7,uint8_t(br%256),true};
     auto p=audio_tbc::map(39900000,7,corrected,a,b);if(!p.good)throw std::runtime_error("map invalid");
     if(p.integer+32>=frames)break;
     if(p.integer<31||frames-(p.integer-31)>256)throw std::runtime_error("source expired");
     auto value=audio_tbc::resample(coeff,ring.data()+(p.integer-31)%256,64,p.integer-31,p);const auto& e=expected[corrected];
     if((p.integer<<20|p.fraction)!=e.q||value.left!=e.l||value.right!=e.r||value.good!=e.good)throw std::runtime_error("TBC mismatch");
     checksum=checksum*33+uint16_t(value.left)+uint16_t(value.right)+value.good;corrected++;
    }tbc_seconds+=std::chrono::duration<double>(Clock::now()-ta).count();
   }
  }
  samples+=n;double service=std::chrono::duration<double>(Clock::now()-start).count();times.push_back(service);max_service=std::max(max_service,service);
  if(paced){auto target=begin+std::chrono::duration_cast<Clock::duration>(std::chrono::duration<double>(samples/8000000.0));max_late=std::max(max_late,std::chrono::duration<double>(Clock::now()-target).count());std::this_thread::sleep_until(target);}
 }
 double wall=std::chrono::duration<double>(Clock::now()-begin).count();std::sort(times.begin(),times.end());
 if(frames!=480000||(tbc&&corrected!=479933))throw std::runtime_error("final count");
 std::cout<<"{\"status\":\"PASS\",\"tbc\":"<<tbc<<",\"paced\":"<<paced<<",\"frames\":"<<frames<<",\"corrected\":"<<corrected<<",\"checksum\":"<<checksum<<",\"wall_s\":"<<wall<<",\"cpu_s\":"<<double(std::clock()-cpu)/CLOCKS_PER_SEC<<",\"realtime_factor\":"<<10/wall<<",\"tbc_service_s\":"<<tbc_seconds<<",\"block_p99_ms\":"<<times[times.size()*99/100]*1000<<",\"block_max_ms\":"<<max_service*1000<<",\"max_lateness_ms\":"<<max_late*1000<<"}\n";
 return 0;}catch(const std::exception&e){std::cerr<<e.what()<<"\n";return 1;}}
