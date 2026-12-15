#include "dec_f2sectioncorrection.h"
#include "efm_metadata_boundary.hpp"
#include <cassert>
#include <iostream>

int main() {
    unsigned cases = 0;
    for (int gap : {0, 1, 2, 4}) for (int endTime : {0, 1, 4, 17}) {
        F2SectionCorrection decoder;
        int emitted = 0;
        const int right = 12 + gap;
        for (int n=0; n<48; ++n) {
            F2Section s;
            s.metadata.setValid(n<12 || n>=right);
            s.metadata.endgame_good = true;
            s.metadata.setTrackNumber(n<right ? 1 : 2);
            s.metadata.setSectionTime(SectionTime(n<right ? n : endTime+n-right));
            s.metadata.setAbsoluteSectionTime(SectionTime(n));
            for (int j=0; j<98; ++j) {
                F2Frame f;
                f.setData(QVector<quint8>(32,(n+j)%256));
                f.setErrorData(QVector<bool>(32,(n+j)%13==0));
                s.pushFrame(f);
            }
            decoder.pushSection(s);
            while (decoder.isReady()) {
                auto out=decoder.popSection();
                int i=emitted++;
                bool next=i>=right || (i>=12 && endTime>=right-i);
                assert(out.metadata.absoluteSectionTime().frames()==i && out.metadata.isValid());
                assert(out.metadata.endgame_good == (i<12 || i>=right));
                assert(out.metadata.trackNumber()==(next ? 2 : 1));
                assert(out.metadata.sectionTime().frames()==(next ? endTime+i-right : i));
                for (int j=0;j<98;++j) {
                    assert(out.frame(j).data()==QVector<quint8>(32,(i+j)%256));
                    assert(out.frame(j).errorData()==QVector<bool>(32,(i+j)%13==0));
                }
            }
        }
        assert(emitted>=46);
        ++cases;
    }
    F2SectionCorrection decoder;
    bool caught = false;
    try {
        for (int n=0; n<=13; ++n) {
            F2Section s;
            s.metadata.setValid(n!=12);
            s.metadata.setAbsoluteSectionTime(SectionTime(n));
            s.metadata.setSectionTime(SectionTime(n==11 ? 269999 : (n==13 ? 0 : n)));
            s.metadata.setTrackNumber(n<13 ? 1 : 2);
            for (int i=0; i<98; ++i) {
                F2Frame frame;
                frame.setData(QVector<quint8>(32,0));
                frame.setErrorData(QVector<bool>(32,false));
                s.pushFrame(frame);
            }
            decoder.pushSection(s);
            while (decoder.isReady()) decoder.popSection();
        }
    } catch (const EfmMetadataBoundary &boundary) {
        caught = !boundary.held_clock;
    }
    assert(caught);
    std::cout << "PASS " << cases << " repair windows, continuous absolute time, frame bytes and error masks preserved\n";
}
