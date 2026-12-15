// SPDX-License-Identifier: GPL-3.0-or-later
#include "efm_incremental.h"
#include "dec_tvaluestochannel.h"
#include "dec_channeltof3frame.h"
#include "dec_f3frametof2section.h"
#include "dec_f2sectioncorrection.h"
#include "dec_f2sectiontof1section.h"
#include "dec_f1sectiontodata24section.h"
#include "dec_data24toaudio.h"
#include "dec_audiocorrection.h"
#include "endgame_bounds.h"
#include "efm_metadata_boundary.hpp"
#include <utility>
#include <deque>
#include <cstdio>
#include <cstdlib>
struct EfmIncremental::Impl {
    struct Pipeline {
        TvaluesToChannel t; ChannelToF3Frame channel; F3FrameToF2Section section;
        F2SectionCorrection correction; F2SectionToF1Section circ;
        F1SectionToData24Section data; Data24ToAudio audio; AudioCorrection conceal;
    };
    std::unique_ptr<Pipeline> pipe;
    efm_reader reader{};
    QByteArray pending;
    PcmSink sink; BoundarySink boundary; void *ctx;
    uint64_t generation=0, source=0;
    uint16_t epoch=0; uint8_t fraction=0;
    struct Edge {uint8_t t,fraction;uint64_t rf;};
    std::deque<Edge> edges;
    uint64_t frame_ordinal=0;
    FILE *trace_file=nullptr;
    void trace(const char *stage,const SectionMetadata&m){if(trace_file)fprintf(trace_file,"%s %d %llu %llu %u valid=%u repaired=%u mode=%u leadin=%u\n",stage,m.absoluteSectionTime().frames(),(unsigned long long)source,(unsigned long long)m.endgame_rf,unsigned(m.endgame_good),unsigned(m.isValid()),unsigned(m.isRepaired()),unsigned(m.qMode()),unsigned(m.endgame_leadin_clock));}
    ~Impl(){if(trace_file)fclose(trace_file);}
    #ifdef ENDGAME_EFM_TEST_BREAK_RF
    bool test_break=false;
    #endif
    #ifdef ENDGAME_EFM_TEST_METADATA_RF
    bool test_metadata=false;
    #endif
    bool done=false;
    unsigned stable_events=0,acquisition_remaining=0;
    void tag(F3Frame &f,const QByteArray &values) {
        f.endgame_ordinal=frame_ordinal++;
        size_t match=0,matches=0;
        // Require exact, unique unmodified 588-channel-bit frame and a preceding edge.
        unsigned bits=0;for(auto v:values)bits+=uint8_t(v);
        if(bits==588 && values.size()>=2 && uint8_t(values[0])==11 && uint8_t(values[1])==11)
        for(size_t i=1;i+size_t(values.size())+1<edges.size();++i){
            if(edges[i+values.size()].t!=11||edges[i+values.size()+1].t!=11)continue;
            bool same=true;for(int k=0;k<values.size();++k)if(edges[i+k].t!=uint8_t(values[k])){same=false;break;}
            if(same){match=i;++matches;}
        }
        if(matches==1){
            f.endgame_good=true;f.endgame_rf=edges[match-1].rf;f.endgame_fraction=edges[match-1].fraction;
            // Keep the final edge as the predecessor of the next frame.
            edges.erase(edges.begin(),edges.begin()+match+values.size()-1);
        }
    }
    Impl(PcmSink s, BoundarySink b, void *c,unsigned stable=0):sink(s),boundary(b),ctx(c),stable_events(stable) { efm_reader_init(&reader); pending.reserve(256);if(const char*p=std::getenv("ENDGAME_EFM_TRACE")){trace_file=fopen(p,"w");if(!trace_file)throw std::runtime_error("trace file");} }
    void reset(unsigned reason,uint32_t lost=0) {
        const unsigned discarded=static_cast<unsigned>(pending.size());
        pending.clear(); edges.clear();frame_ordinal=0;pipe.reset(); ++generation;
        boundary(ctx,{generation,source,lost,epoch,reason,discarded});
        acquisition_remaining=(reason==EFM_BREAK||reason==EFM_METADATA_BREAK||reason==EFM_CLOCK_HOLD)?stable_events:0;
        if(reason!=512&&!acquisition_remaining)pipe=std::make_unique<Pipeline>();
    }
    void output() {
        while(pipe->conceal.isReady()) {
            const auto a=pipe->conceal.popSection();trace("output",a.metadata);
            EfmPcmBlock block{};
            block.generation=generation; block.source_watermark=source;
            block.epoch=epoch; block.fraction=fraction;
            block.section_time=a.metadata.absoluteSectionTime().frames();
            block.section_rf=a.metadata.endgame_rf;block.section_fraction=a.metadata.endgame_fraction;
            block.section_rf_good=a.metadata.endgame_good && a.metadata.endgame_section==block.section_time;
            for(int j=0;j<98;++j) {
                auto frame=a.frame(j); const auto samples=frame.data();
                const auto errors=frame.errorData(); const auto concealed=frame.concealedData();
                for(int i=0;i<12;++i) {
                    block.samples[j*12+i]=samples[i];
                    block.quality[j*12+i]=(errors[i]?1:0)|(concealed[i]?2:0);
                }
            }
            sink(ctx,block); // synchronous: caller must accept or throw, never retain reference
        }
    }
    void drain() {
        while(pipe->t.isReady()) {
            auto channel_values=pipe->t.popFrame();
            pipe->channel.pushFrame(channel_values);
            while(pipe->channel.isReady()) {
                auto frame=pipe->channel.popFrame();tag(frame,channel_values);pipe->section.pushFrame(frame);
                while(pipe->section.isReady()){auto s=pipe->section.popSection();trace("section",s.metadata);pipe->correction.pushSection(s);}
            }
        }
        while(pipe->correction.isReady()) {
            auto s=pipe->correction.popSection();trace("metadata",s.metadata);pipe->circ.pushSection(s);
            while(pipe->circ.isReady()) {
                auto s=pipe->circ.popSection();trace("circ",s.metadata);pipe->data.pushSection(s);
                while(pipe->data.isReady()) {
                    pipe->audio.pushSection(pipe->data.popSection());
                    while(pipe->audio.isReady()){auto s=pipe->audio.popSection();trace("audio",s.metadata);pipe->conceal.pushSection(s);}
                    output();
                }
            }
        }
    }
    void process() {
        try {
            #ifdef ENDGAME_EFM_TEST_METADATA_RF
            if(!test_metadata&&source>=ENDGAME_EFM_TEST_METADATA_RF){test_metadata=true;throw EfmMetadataBoundary();}
            #endif
            pipe->t.pushFrame(pending); pending.clear(); drain(); }
        catch(const EfmMetadataBoundary &e) {fprintf(stderr,"%s\n",e.what());reset(e.held_clock?EFM_CLOCK_HOLD:EFM_METADATA_BREAK);}
        catch(const EndgameBounds &e) {fprintf(stderr,"%s\n",e.what());reset(256);}
    }
    static void record(void *ctx,const efm_record *r) {
        auto &p=*static_cast<Impl *>(ctx);
        p.source=r->source; p.fraction=r->fraction; p.epoch=r->epoch;
        if(r->flags!=EFM_DATA) {p.reset(r->flags,r->lost_mod32);return;}
        #ifdef ENDGAME_EFM_TEST_BREAK_RF
        if(!p.test_break&&p.source>=ENDGAME_EFM_TEST_BREAK_RF){p.test_break=true;p.reset(EFM_BREAK);}
        #endif
        if(p.acquisition_remaining){
            if(--p.acquisition_remaining)return;
            p.pipe=std::make_unique<Pipeline>();
        }
        p.edges.push_back({r->t,r->fraction,r->source});if(p.edges.size()>2048)p.edges.pop_front();
        p.pending.append(static_cast<char>(r->t));
        if(p.pending.size()==256)p.process();
    }
};
EfmIncremental::EfmIncremental(PcmSink s,BoundarySink b,void *c):p(std::make_unique<Impl>(s,b,c)) {}
EfmIncremental::EfmIncremental(PcmSink s,BoundarySink b,void *c,unsigned stable):p(std::make_unique<Impl>(s,b,c,stable)) {}
EfmIncremental::~EfmIncremental()=default;
bool EfmIncremental::feed(const uint8_t *data,size_t bytes) {
    if(p->done)return false;
    if(efm_reader_feed(&p->reader,data,bytes,Impl::record,p.get())) {p->reset(512);p->done=true;return false;}
    return true;
}
bool EfmIncremental::finish(bool flush) {
    if(p->done)return false;
    p->done=true;
    if(efm_reader_finish(&p->reader)) {p->reset(512);return false;}
    if(flush && p->pipe) {
        if(!p->pending.isEmpty())p->process();
        // A metadata failure while processing the tail may enter acquisition
        // holdoff and leave no decoder pipeline to flush.
        try {if(p->pipe){p->pipe->correction.flush();p->drain();p->pipe->conceal.flush();p->output();}}
        catch(const EfmMetadataBoundary &e) {fprintf(stderr,"%s\n",e.what());p->reset(e.held_clock?EFM_CLOCK_HOLD:EFM_METADATA_BREAK);}
        catch(const EndgameBounds &e) {fprintf(stderr,"%s\n",e.what());p->reset(256);}
    }
    p->pending.clear();p->pipe.reset();return true;
}
