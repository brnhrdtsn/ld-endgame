// Bounded continuous RF oracle; preserves filter state across input blocks.
#define ENDGAME_ANALOG_LIBRARY
#include "hps_analog_bench.cpp"
int main(int argc,char**argv){try{
 if(argc!=6)throw std::runtime_error("coeff lds first samples output-prefix");
 Config c(argv[1]);Pipeline decoder(c,false,-1);Fir<101,5,13,18> common(c.common,false);
 uint64_t first=std::stoull(argv[3]),count=std::stoull(argv[4]),hash=14695981039346656037ULL,total=0;
 if(first%16||count%16||!count||count>400000000)throw std::runtime_error("extent");
 std::ifstream in(argv[2],std::ios::binary);in.seekg(first/4*5);
 std::string prefix=argv[5];FILE* pcm=fopen((prefix+".pcm").c_str(),"wb");if(!pcm)throw std::runtime_error("output");
 std::vector<unsigned char> bytes(500000);std::vector<uint32_t> words;words.reserve(80000);
 for(uint64_t done=0;done<count;){size_t n=std::min<uint64_t>(400000,count-done),size=n/4*5;in.read(reinterpret_cast<char*>(bytes.data()),size);if(!in)throw std::runtime_error("short source");words.clear();
  for(size_t i=0;i<size;i+=5){uint64_t v=0;for(unsigned j=0;j<5;j++)v=(v<<8)|bytes[i+j];
   for(int shift=30;shift>=0;shift-=10){Sample s;if(common.push({2*int32_t((v>>shift)&1023)-1023,true},s)){uint32_t w=uint16_t(s.v)|(uint32_t(s.good)<<16);words.push_back(w);hash=(hash^w)*1099511628211ULL;total++;}}
  }decoder.block_common(words.data(),words.size(),pcm,false);done+=n;
 }
 if(fclose(pcm))throw std::runtime_error("close");std::ofstream info(prefix+".common",std::ios::binary);info.write(reinterpret_cast<const char*>(&total),8);info.write(reinterpret_cast<const char*>(&hash),8);
 std::cout<<"PASS samples="<<count<<" common="<<total<<" hash="<<hash<<" pcm="<<decoder.outputs<<"\n";
 return 0;
 }catch(const std::exception&e){std::cerr<<e.what()<<"\n";return 1;}}
