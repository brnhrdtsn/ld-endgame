// SPDX-License-Identifier: GPL-3.0-or-later
#include "efm_incremental.h"
#include <cstdio>
#include <cstdlib>
#include <vector>
#include <stdexcept>
#include <QLoggingCategory>
struct Output {FILE *pcm,*quality,*meta,*provenance;};
static void pcm(void *c,const EfmPcmBlock &b) {
    auto &o=*static_cast<Output *>(c);
    unsigned char bytes[2352];
    for(unsigned i=0;i<1176;i++){bytes[2*i]=b.samples[i]&255;bytes[2*i+1]=(uint16_t)b.samples[i]>>8;}
    if(fwrite(bytes,1,sizeof(bytes),o.pcm)!=sizeof(bytes)||fwrite(b.quality,1,1176,o.quality)!=1176)throw std::runtime_error("write");
    if(o.provenance)fprintf(o.provenance,"%llu %u %d %llu %u %u\n",(unsigned long long)b.generation,b.epoch,b.section_time,(unsigned long long)b.section_rf,b.section_fraction,unsigned(b.section_rf_good));
    fprintf(o.meta,"P %llu %u %llu %u %d\n",(unsigned long long)b.generation,b.epoch,(unsigned long long)b.source_watermark,b.fraction,b.section_time);
}
static void boundary(void *c,const EfmBoundary &b) {
    auto &o=*static_cast<Output *>(c);
    fprintf(o.meta,"B %llu %u %llu %u %u %u\n",(unsigned long long)b.generation,b.epoch,(unsigned long long)b.source,b.reason,b.lost_mod32,b.discarded_pending_events);
}
int main(int argc,char **argv) {
    if(argc!=7&&argc!=8)return 2; // input, PCM, quality, metadata, input chunk bytes, reference EOF flush 0/1
    const unsigned chunk=static_cast<unsigned>(strtoul(argv[5],nullptr,10));
    if(!chunk||chunk>65536)return 2;
    FILE *in=fopen(argv[1],"rb");Output out{fopen(argv[2],"wb"),fopen(argv[3],"wb"),fopen(argv[4],"w"),argc==8?fopen(argv[7],"w"):nullptr};
    if(!in||!out.pcm||!out.quality||!out.meta||(argc==8&&!out.provenance))return 2;
    QLoggingCategory::setFilterRules("*.debug=false\n*.info=false");
    int result=0;
    try {
        EfmIncremental decoder(pcm,boundary,&out);std::vector<uint8_t> bytes(chunk);size_t n;
        while((n=fread(bytes.data(),1,bytes.size(),in)))if(!decoder.feed(bytes.data(),n)){result=3;break;}
        if(!result && !decoder.finish(atoi(argv[6])!=0))result=3;
        if(ferror(in))result=2;
    } catch(const std::exception &e) {fprintf(stderr,"%s\n",e.what());result=4;}
    if(out.provenance&&fclose(out.provenance))result=2;
    fclose(in);if(fclose(out.pcm)||fclose(out.quality)||fclose(out.meta))result=2;return result;
}
