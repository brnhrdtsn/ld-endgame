#include "../hps/audio_return_writer.hpp"
#include <fstream>
#include <iostream>
#include <vector>
#include <cassert>
struct IO {
 std::array<uint32_t,32> regs{};std::vector<std::pair<unsigned,uint32_t>> writes;
 IO(){regs[0]=0x41435431;regs[16]=0x50434d31;}
 uint32_t read(unsigned w){return regs.at(w);}
 void write(unsigned w,uint32_t v){writes.emplace_back(w,v);if(w==0){regs[11]++;regs[1]=20;}else if(w==16){if(v==1)regs[17]=20;else if(v==2)regs[17]=4;}else regs.at(w)=v;}
 void packet(uint64_t e,uint64_t first,uint32_t seq,const audio_return::Sample* s,unsigned n){for(uint32_t v:{uint32_t(e),uint32_t(e>>32),uint32_t(first),uint32_t(first>>32),seq,n,0U,0U})write(22,v);for(unsigned k=0;k<n;k++){write(23,uint16_t(s[k].left)|(uint32_t(uint16_t(s[k].right))<<16));write(24,s[k].good);}}
 template<class F> void wait(F f){for(int k=0;k<20;k++)if(f())return;throw std::runtime_error("timeout");}
};
int main(int argc,char**argv){assert(argc==2);IO io;audio_return::Writer<IO> writer(io);
 constexpr uint64_t epoch=0x100000001ULL;writer.begin(epoch,65);
 std::array<audio_return::Sample,32> samples{};for(int k=0;k<32;k++)samples[k]={int16_t(100+k),int16_t(-100-k),3};
 writer.pcm(epoch,65,samples.data(),32);writer.map(epoch,0x100001000ULL,0,0);
 std::ofstream out(argv[1]);for(auto [a,v]:io.writes)out<<std::hex<<a<<" "<<v<<"\n";assert(out.good());
 size_t n=io.writes.size();unsigned rejected=0;
 auto bad=[&](auto f){try{f();}catch(const std::runtime_error&){rejected++;return;}throw std::runtime_error("accepted bad request");};
 bad([&]{writer.pcm(epoch,65,samples.data(),32);});bad([&]{writer.pcm(epoch-1,97,samples.data(),32);});
 bad([&]{writer.pcm(epoch,97,samples.data(),0);});bad([&]{writer.pcm(epoch,97,samples.data(),257);});
 samples[3].good=4;bad([&]{writer.pcm(epoch,97,samples.data(),32);});bad([&]{writer.map(epoch-1,0,0,0);});
 assert(io.writes.size()==n&&rejected==6);io.regs[1]|=8;bad([&]{writer.check();});io.regs[1]=20;
 writer.mute(false);writer.mute();writer.stop();bad([&]{writer.pcm(epoch,97,samples.data(),32);});
 IO unknown;unknown.regs[0]=0;bad([&]{audio_return::Writer<IO> nope(unknown);});
 IO stalled;stalled.regs[1]=2;audio_return::Writer<IO> blocked(stalled);bad([&]{blocked.begin(4);});assert(stalled.writes.empty());
 // Every decoded source uses identical PCM delivery. Encoded/unknown formats
 // must fail before even a session command reaches the hardware.
 samples[3].good=3;
 for(auto source:{audio_stream::Source::analog,audio_stream::Source::digital_pcm,audio_stream::Source::dts,audio_stream::Source::ac3}){
  IO route;audio_return::Writer<IO> w(route);audio_stream::ReturnFormat f;f.source=source;
  w.begin(epoch,65,f);w.pcm(epoch,65,samples.data(),1);w.stop();
 }
 for(unsigned k=0;k<8;k++){
  IO route;audio_return::Writer<IO> w(route);audio_stream::ReturnFormat f;
  switch(k){case 0:f.version=2;break;case 1:f.source=audio_stream::Source(99);break;
   case 2:f.payload=audio_stream::Payload::encoded_reserved;break;
   case 3:f.payload=audio_stream::Payload::efm_records;break;
   case 4:f.rate=44100;break;case 5:f.channels=6;break;
   case 6:f.bits=24;break;case 7:f.payload=audio_stream::Payload::ac3_rf_reserved;break;}
  bad([&]{w.begin(epoch,65,f);});assert(route.writes.empty());
 }
 IO native;native.regs[15]=0x41520000U|44100U;audio_return::Writer<IO> nw(native);
 audio_stream::ReturnFormat nf;nf.rate=44100;nf.source=audio_stream::Source::digital_pcm;
 nw.begin(epoch,65,nf);nw.pcm(epoch,65,samples.data(),32);nw.stop();auto default_format=audio_stream::ReturnFormat{};bad([&]{nw.begin(epoch+1,65,default_format);});
 IO wrong;wrong.regs[15]=0x41520000U|48000U;audio_return::Writer<IO> ww(wrong);bad([&]{ww.begin(epoch,65,nf);});assert(wrong.writes.empty());
 IO diagnostic;diagnostic.regs[15]=0x41530000U|44100U;audio_return::Writer<IO> dw(diagnostic);
 bad([&]{dw.begin(epoch,65,nf);});assert(diagnostic.writes.empty());dw.begin(epoch,65,nf,true);dw.pcm(epoch,65,samples.data(),32);dw.stop();
 IO analog_first;analog_first.regs[15]=0x41530000U|44100U;audio_return::Writer<IO> aw(analog_first);
 auto af=nf;af.source=audio_stream::Source::analog;
 aw.begin(epoch,65,af,true);aw.pcm(epoch,65,samples.data(),32);aw.stop();
 assert(analog_first.writes==diagnostic.writes);
 IO normal;normal.regs[15]=0x41520000U|44100U;audio_return::Writer<IO> normal_writer(normal);bad([&]{normal_writer.begin(epoch,65,nf,true);});assert(normal.writes.empty());
 using S=audio_stream::Source;using P=audio_stream::Payload;
 for(auto source:{S::analog,S::digital_pcm,S::dts,S::ac3,S(99)})
  for(auto payload:{P::analog_common,P::efm_records,P::pcm_s16_stereo,P::ac3_rf_reserved,P::encoded_reserved,P(99)}){
   assert(audio_stream::input_matches(source,payload)==((source==S::analog&&payload==P::analog_common)||((source==S::digital_pcm||source==S::dts)&&payload==P::efm_records)));
   assert(audio_stream::current_board_input(source,payload)==(source==S::analog&&payload==P::analog_common));
  }
 std::cout<<"PASS AUDIO_RETURN_WRITER rejected="<<rejected<<" trace_writes="<<n<<"\n";
}
