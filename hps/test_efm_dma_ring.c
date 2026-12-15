/* SPDX-License-Identifier: GPL-3.0-or-later */
#include "efm_dma_ring.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static unsigned checks;
#define CHECK(x) do { if(!(x)){fprintf(stderr,"FAIL line %d: %s\n",__LINE__,#x);exit(1);} ++checks;} while(0)
static void restart(struct efm_dma_ring *r) {
    efm_ring_stop(r);CHECK(efm_ring_quiesced(r,1));CHECK(efm_ring_start(r));
}
static void directed(void) {
    struct efm_dma_ring r;struct efm_ring_token a,b,c,read;unsigned slot;size_t bytes;
    CHECK(!efm_ring_init(&r,0));CHECK(!efm_ring_init(&r,65));CHECK(efm_ring_init(&r,2));
    CHECK(!efm_ring_issue(&r,&a,&slot));CHECK(efm_ring_start(&r));CHECK(!efm_ring_start(&r));
    CHECK(efm_ring_issue(&r,&a,&slot)&&slot==0);CHECK(!efm_ring_acquire(&r,&read,&slot,&bytes));
    CHECK(efm_ring_complete(&r,a,16,1));CHECK(efm_ring_acquire(&r,&read,&slot,&bytes)&&bytes==16);
    CHECK(!efm_ring_acquire(&r,&b,&slot,&bytes));CHECK(efm_ring_issue(&r,&b,&slot)&&slot==1);
    CHECK(efm_ring_complete(&r,b,EFM_RING_BLOCK_BYTES,1));
    CHECK(!efm_ring_issue(&r,&c,&slot));CHECK(r.state==EFM_RING_FAULT && r.fault==EFM_RING_FULL && r.loss_unknown);
    CHECK(!efm_ring_acquire(&r,&c,&slot,&bytes));CHECK(!efm_ring_start(&r));
    efm_ring_stop(&r);CHECK(!efm_ring_quiesced(&r,0));CHECK(!efm_ring_quiesced(&r,1));
    CHECK(!efm_ring_release(&r,read));CHECK(efm_ring_quiesced(&r,1));CHECK(efm_ring_start(&r));
    CHECK(!efm_ring_complete(&r,a,16,1));CHECK(r.state==EFM_RING_RUNNING && r.stale_completions==1);
    CHECK(efm_ring_issue(&r,&a,&slot));CHECK(efm_ring_issue(&r,&b,&slot));
    CHECK(!efm_ring_complete(&r,b,16,1));CHECK(r.fault==EFM_RING_PROTOCOL);
    CHECK(!efm_ring_complete(&r,a,16,1));CHECK(r.inflight==0);restart(&r);
    for(size_t n=0;n<=EFM_RING_BLOCK_BYTES+16;n++) {
        CHECK(efm_ring_issue(&r,&a,&slot));int valid=n>0 && n<=EFM_RING_BLOCK_BYTES && n%16==0;
        CHECK(efm_ring_complete(&r,a,n,1)==valid);
        if(valid){CHECK(efm_ring_acquire(&r,&read,&slot,&bytes)&&bytes==n);CHECK(efm_ring_release(&r,read));}
        else {CHECK(r.fault==EFM_RING_PROTOCOL);restart(&r);}
    }
    CHECK(efm_ring_issue(&r,&a,&slot));CHECK(!efm_ring_complete(&r,a,16,0));CHECK(r.fault==EFM_RING_DMA_ERROR);restart(&r);
    CHECK(efm_ring_issue(&r,&a,&slot));CHECK(efm_ring_complete(&r,a,16,1));CHECK(!efm_ring_complete(&r,a,16,1));CHECK(r.fault==EFM_RING_PROTOCOL);restart(&r);
    CHECK(efm_ring_issue(&r,&a,&slot));CHECK(efm_ring_complete(&r,a,16,1));CHECK(efm_ring_acquire(&r,&read,&slot,&bytes));
    b=read;++b.ticket;CHECK(!efm_ring_release(&r,b));CHECK(r.reader_active);CHECK(!efm_ring_release(&r,read));restart(&r);
    CHECK(efm_ring_issue(&r,&a,&slot));efm_ring_stop(&r);CHECK(!efm_ring_complete(&r,a,16,1));CHECK(!r.inflight);
    CHECK(efm_ring_quiesced(&r,1));CHECK(efm_ring_start(&r));
    CHECK(efm_ring_issue(&r,&a,&slot));efm_ring_stop(&r);CHECK(efm_ring_quiesced(&r,1));CHECK(efm_ring_start(&r));
    CHECK(!efm_ring_complete(&r,a,16,1));CHECK(r.state==EFM_RING_RUNNING);
    r.issued=r.published=r.consumed=UINT64_MAX;CHECK(!efm_ring_issue(&r,&a,&slot));CHECK(r.fault==EFM_RING_COUNTER_LIMIT);restart(&r);
    r.completed_blocks=r.released_blocks=UINT64_MAX;
    CHECK(efm_ring_issue(&r,&a,&slot));CHECK(efm_ring_complete(&r,a,16,1));CHECK(efm_ring_acquire(&r,&read,&slot,&bytes));CHECK(efm_ring_release(&r,read));
    CHECK(r.completed_blocks==UINT64_MAX && r.released_blocks==UINT64_MAX);
    efm_ring_stop(&r);CHECK(efm_ring_quiesced(&r,1));r.session=UINT64_MAX;CHECK(!efm_ring_start(&r));
}
static uint64_t memory[EFM_RING_SLOTS][EFM_RING_BLOCK_BYTES/8];
static uint64_t deadline(uint64_t blocks) { return (blocks*1024*1000000000ULL+1440600-1)/1440600; }
/* Deterministic1us event model: producer never waits, CPU work pauses in a stall.
 * DMA writes one block over its arrival interval; this is not an AXI/PHY model. */
static void timing(const char *name,unsigned stall_us,unsigned repeat_us,unsigned speed100,int expect_fault) {
    struct efm_dma_ring r;struct efm_ring_token dma,reader;unsigned write_slot=0,read_slot=0;size_t bytes;
    CHECK(efm_ring_init(&r,64));CHECK(efm_ring_start(&r));CHECK(efm_ring_issue(&r,&dma,&write_slot));
    uint64_t completed=0,seen=0,remaining=0,full_at=0;int reading=0;
    for(uint64_t now=0;now<1000000000ULL;now+=1000) {
        if(now>=deadline(completed+1)) {
            for(unsigned i=0;i<EFM_RING_BLOCK_BYTES/8;i++)memory[write_slot][i]=completed*(EFM_RING_BLOCK_BYTES/8)+i;
            CHECK(efm_ring_complete(&r,dma,EFM_RING_BLOCK_BYTES,1));++completed;
            if(!efm_ring_issue(&r,&dma,&write_slot)){full_at=now;break;}
        }
        int stalled=(repeat_us ? (now/1000)%repeat_us : now/1000)<stall_us;
        if(stalled)continue;
        if(reading) {
            if(remaining>1000)remaining-=1000;
            else {
                for(unsigned i=0;i<EFM_RING_BLOCK_BYTES/8;i++)CHECK(memory[read_slot][i]==seen*(EFM_RING_BLOCK_BYTES/8)+i);
                CHECK(efm_ring_release(&r,reader));++seen;reading=0;
            }
        }
        if(!reading && efm_ring_acquire(&r,&reader,&read_slot,&bytes)) {
            CHECK(bytes==EFM_RING_BLOCK_BYTES);reading=1;remaining=deadline(1)*100/speed100;
        }
    }
    CHECK((r.state==EFM_RING_FAULT)==expect_fault);
    if(expect_fault){CHECK(r.fault==EFM_RING_FULL && r.loss_unknown);CHECK(!efm_ring_acquire(&r,&dma,&write_slot,&bytes));}
    if(reading) {
        for(unsigned i=0;i<EFM_RING_BLOCK_BYTES/8;i++)CHECK(memory[read_slot][i]==seen*(EFM_RING_BLOCK_BYTES/8)+i);
        CHECK(efm_ring_release(&r,reader)==!expect_fault);
    }
    printf("CASE %s high_water=%u completed=%llu consumed=%llu overflow_ns=%llu\n",name,r.high_water,(unsigned long long)completed,(unsigned long long)seen,(unsigned long long)full_at);
    restart(&r);
}
int main(void) {
    directed();
    timing("continuous",0,0,175,0);
    timing("measured_19_33ms_every100ms",19330,100000,175,0);
    timing("40ms_every100ms",40000,100000,175,0);
    timing("50ms_startup",50000,0,175,1);
    timing("20ms_every25ms",20000,25000,175,1);
    timing("consumer_half_speed",0,0,50,1);
    printf("PASS %u checks\n",checks);return 0;
}
