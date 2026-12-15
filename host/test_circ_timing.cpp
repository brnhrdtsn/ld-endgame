// ECMA-130 Annex C encoder used only to verify the actual CIRC decoder latency.
#include "dec_f2sectiontof1section.h"
#include "ezpwd/rs"
#include <array>
#include <vector>
#include <cstdio>
#include <stdexcept>
template<size_t S,size_t P>struct TestRS;
template<size_t P>struct TestRS<255,P>:public __RS(TestRS,quint8,255,P,0x11D,0,1,false);
static quint8 sample(int n,int k){unsigned x=unsigned(n)*2654435761u+unsigned(k)*2246822519u;x^=x>>13;x*=3266489917u;return x>>24;}
int main(){
 constexpr int frames=1960;TestRS<255,251> rs;
 std::vector<std::vector<quint8>> q(frames),p(frames);
 const int permutation[]={0,1,8,9,16,17,2,3,10,11,18,19,4,5,12,13,20,21,6,7,14,15,22,23};
 for(int n=0;n<frames;n++){
  std::vector<quint8> data;
  for(int k=0;k<24;k++){int t=n-(k<12?2:0);data.push_back(t<0?0:sample(t,permutation[k]));}
  q[n].insert(q[n].end(),data.begin(),data.begin()+12);q[n].insert(q[n].end(),4,0);q[n].insert(q[n].end(),data.begin()+12,data.end());
  if(rs.decode(q[n],std::vector<int>{12,13,14,15})<0)throw std::runtime_error("C2 parity construction");
  data.clear();for(int k=0;k<28;k++)data.push_back(n<4*k?0:q[n-4*k][k]);rs.encode(data);p[n]=data;
 }
 F2SectionToF1Section decoder;int checked=0;
 for(int section=0;section<frames/98;section++){
  F2Section in;in.metadata.setAbsoluteSectionTime(SectionTime(section));
  for(int j=0;j<98;j++){
   int n=section*98+j;QVector<quint8> data(32);
   for(int k=0;k<32;k++){int t=n-((k%2)==0?1:0);data[k]=(t<0?0:p[t][k])^((k>=28||(k>=12&&k<16))?255:0);}
   F2Frame f;f.setData(data);f.setErrorData(QVector<bool>(32,false));f.setPaddedData(QVector<bool>(32,false));in.pushFrame(f);
  }
  decoder.pushSection(in);if(!decoder.isReady())throw std::runtime_error("no section");auto out=decoder.popSection();
  for(int j=0;j<98;j++){int n=section*98+j;if(n<222)continue;auto f=out.frame(j);for(int k=0;k<24;k++)if(f.data()[k]!=sample(n-111,k)||f.errorData()[k])throw std::runtime_error("CIRC timing/data mismatch");checked++;}
 }
 printf("PASS CIRC_ENCODER_ROUNDTRIP frames=%d bytes=%d delay_efm_frames=111 delay_stereo_frames=666\n",checked,checked*24);
}
