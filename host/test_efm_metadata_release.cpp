#include "dec_f2sectioncorrection.h"
#include <fstream>
#include <stdexcept>
#include <QLoggingCategory>
int main(int argc,char**argv){if(argc!=2)return 2;QLoggingCategory::setFilterRules("*.debug=false\n*.info=false");std::ofstream out(argv[1],std::ios::binary);F2SectionCorrection c;unsigned count=0;
 auto drain=[&](){while(c.isReady()){auto s=c.popSection();out<<s.metadata.absoluteSectionTime().frames()<<' '<<s.metadata.sectionTime().frames()<<' '<<int(s.metadata.trackNumber())<<' '<<s.metadata.isValid()<<'\n';for(int j=0;j<98;j++){auto f=s.frame(j);for(int k=0;k<32;k++){out.put(f.data()[k]);out.put(f.errorData()[k]);out.put(f.paddedData()[k]);}}count++;}};
 for(int n=0;n<40;n++){if(n==20)continue;F2Section s;s.metadata.setAbsoluteSectionTime(SectionTime(100+n));s.metadata.setSectionTime(SectionTime(100+n));s.metadata.setTrackNumber(1);s.metadata.setValid(n!=7&&n!=8&&n!=12&&n!=25);
 for(int j=0;j<98;j++){F2Frame f;f.setData(QVector<quint8>(32,n));f.setErrorData(QVector<bool>(32,false));f.setPaddedData(QVector<bool>(32,false));s.pushFrame(f);}c.pushSection(s);drain();}c.flush();drain();if(count!=40||!out)throw std::runtime_error("metadata extent");
}
