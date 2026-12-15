// Exercise the live ADC variant of ld-decode's F2 section correction.
#include "dec_f2sectioncorrection.h"
#include "efm_metadata_boundary.hpp"
#include "endgame_bounds.h"
#include <cassert>

static void feed(F2SectionCorrection& decoder, int time, bool valid = true) {
    F2Section section;
    section.metadata.setValid(valid);
    section.metadata.setAbsoluteSectionTime(SectionTime(time));
    section.metadata.setSectionTime(SectionTime(time));
    section.metadata.setTrackNumber(1);
    for (int i=0; i<98; ++i) {
        F2Frame frame;
        frame.setData(QVector<quint8>(32, 0));
        frame.setErrorData(QVector<bool>(32, false));
        section.pushFrame(frame);
    }
    decoder.pushSection(section);
    while (decoder.isReady()) decoder.popSection();
}

int main() {
    F2SectionCorrection decoder;
    for (int i=0; i<32; ++i) feed(decoder,i);
    feed(decoder,30);  // A single late section is tolerated.
    feed(decoder,32);
    feed(decoder,30);
    feed(decoder,33,false);
    try { feed(decoder,30); return 1; }
    catch (const EfmMetadataBoundary& error) { assert(error.held_clock); }

    F2SectionCorrection invalid;
    for (int i=0; i<32; ++i) feed(invalid,i);
    try { for (int i=32; i<100; ++i) feed(invalid,i,false); return 2; }
    catch (const EndgameBounds&) {}
}
