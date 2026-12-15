#define ENDGAME_ANALOG_LIBRARY
#include "hps_analog_bench.cpp"
int main(int argc,char** argv){try{
 if(argc!=5)throw std::runtime_error("usage: oracle coeff common output repeats");
 Config config(argv[1]);std::ifstream f(argv[2],std::ios::binary|std::ios::ate);auto bytes=f.tellg();
 if(!f||bytes<=0||bytes%8||bytes>64*1024*1024)throw std::runtime_error("input");
 std::vector<uint32_t> input(size_t(bytes)/4);f.seekg(0);f.read(reinterpret_cast<char*>(input.data()),bytes);if(!f)throw std::runtime_error("read");
 unsigned repeats=unsigned(std::stoul(argv[4]));if(repeats<2||repeats>40)throw std::runtime_error("repeats");
 uint64_t period=input.size()/2,total=period*repeats;Pipeline decoder(config,false,-1);
 FILE* out=fopen(argv[3],"wb");if(!out)throw std::runtime_error("output");
 for(uint64_t pos=0;pos<total;){size_t index=pos<period?size_t(pos):size_t(period+pos%period);size_t n=std::min<size_t>(4080,period-pos%period);decoder.block_common(input.data()+index,n,out,false);pos+=n;}
 if(fclose(out))throw std::runtime_error("close");std::cout<<"frames="<<decoder.outputs<<" checksum="<<decoder.checksum<<"\n";return 0;
 }catch(const std::exception& e){std::cerr<<e.what()<<"\n";return 1;}}
