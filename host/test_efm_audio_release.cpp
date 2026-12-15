#include "dec_audiocorrection.h"
#include <fstream>
#include <stdexcept>
#include <QLoggingCategory>
int main(int argc,char**argv){if(argc!=2)return 2;QLoggingCategory::setFilterRules("*.debug=false\n*.info=false");std::ofstream f(argv[1],std::ios::binary);AudioCorrection c;unsigned frames=0;
 auto drain=[&](){while(c.isReady()){auto s=c.popSection();for(int j=0;j<98;j++){auto a=s.frame(j);for(int k=0;k<12;k++){auto x=uint16_t(a.data()[k]);f.put(x&255);f.put(x>>8);f.put(a.errorData()[k]);f.put(a.concealedData()[k]);}frames++;}}};
 for(int n=0;n<40;n++){AudioSection s;s.metadata.setAbsoluteSectionTime(SectionTime(n));
  for(int j=0;j<98;j++){QVector<qint16>d(12);QVector<bool>e(12,false),h(12,false);for(int k=0;k<12;k++){
   d[k]=qint16((n*1297+j*91+k*17)%50000-25000);
   e[k]=(n%7==2&&(j==0||j==97)&&(k==0||k==5||k==6||k==11))||(n%9==5&&(j==20||j==21))||(n==0&&j==0)||(n==39&&j==97)||(n==11);
  }Audio a;a.setData(d);a.setErrorData(e);a.setConcealedData(h);s.pushFrame(a);}c.pushSection(s);drain();}
 c.flush();drain();if(frames!=3920||!f)throw std::runtime_error("conceal output extent");
}
