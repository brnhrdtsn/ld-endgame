/* SPDX-License-Identifier: GPL-3.0-or-later */
#include "efm_dma_ring.h"
#include <string.h>
#include <limits.h>
static void increment(uint64_t *v) { if(*v!=UINT64_MAX)++*v; }
static void fail(struct efm_dma_ring *r,enum efm_ring_fault fault) {
    if(r->state==EFM_RING_RUNNING) {
        r->state=EFM_RING_FAULT;r->fault=fault;r->loss_unknown=1;increment(&r->faults);
        if(fault==EFM_RING_FULL)increment(&r->overflows);
    }
}
int efm_ring_init(struct efm_dma_ring *r,unsigned depth) {
    if(!depth || depth>EFM_RING_SLOTS)return 0;
    memset(r,0,sizeof(*r));r->depth=depth;return 1;
}
int efm_ring_start(struct efm_dma_ring *r) {
    if(r->state!=EFM_RING_OFF || !r->depth || r->session==UINT64_MAX)return 0;
    ++r->session;r->issued=r->published=r->consumed=0;
    r->inflight=r->reader_active=r->high_water=0;
    r->fault=EFM_RING_OK;r->loss_unknown=0;
    memset(r->slots,0,sizeof(r->slots));r->state=EFM_RING_RUNNING;return 1;
}
int efm_ring_issue(struct efm_dma_ring *r,struct efm_ring_token *token,unsigned *slot) {
    if(r->state!=EFM_RING_RUNNING)return 0;
    if(r->issued==UINT64_MAX) {fail(r,EFM_RING_COUNTER_LIMIT);return 0;}
    if(r->issued-r->consumed>=r->depth) {fail(r,EFM_RING_FULL);return 0;}
    *slot=(unsigned)(r->issued%r->depth);
    struct efm_ring_slot *s=&r->slots[*slot];
    if(s->state!=EFM_SLOT_FREE) {fail(r,EFM_RING_PROTOCOL);return 0;}
    token->session=r->session;token->ticket=r->issued++;
    s->ticket=token->ticket;s->bytes=0;s->state=EFM_SLOT_DMA;++r->inflight;
    unsigned used=(unsigned)(r->issued-r->consumed);if(used>r->high_water)r->high_water=used;
    return 1;
}
int efm_ring_complete(struct efm_dma_ring *r,struct efm_ring_token token,size_t bytes,int dma_ok) {
    if(token.session!=r->session) {increment(&r->stale_completions);return 0;}
    if(r->state==EFM_RING_OFF)return 0;
    struct efm_ring_slot *s=&r->slots[token.ticket%r->depth];
    if(s->ticket!=token.ticket || s->state!=EFM_SLOT_DMA) {fail(r,EFM_RING_PROTOCOL);return 0;}
    --r->inflight;s->state=EFM_SLOT_ABORTED;
    if(r->state!=EFM_RING_RUNNING)return 0;
    if(token.ticket!=r->published) {fail(r,EFM_RING_PROTOCOL);return 0;}
    if(!dma_ok) {fail(r,EFM_RING_DMA_ERROR);return 0;}
    if(!bytes || bytes>EFM_RING_BLOCK_BYTES || bytes%16) {fail(r,EFM_RING_PROTOCOL);return 0;}
    s->bytes=(uint32_t)bytes;s->state=EFM_SLOT_READY;++r->published;increment(&r->completed_blocks);return 1;
}
int efm_ring_acquire(struct efm_dma_ring *r,struct efm_ring_token *token,unsigned *slot,size_t *bytes) {
    if(r->state!=EFM_RING_RUNNING || r->reader_active || r->consumed==r->published)return 0;
    *slot=(unsigned)(r->consumed%r->depth);
    struct efm_ring_slot *s=&r->slots[*slot];
    if(s->state!=EFM_SLOT_READY || s->ticket!=r->consumed) {fail(r,EFM_RING_PROTOCOL);return 0;}
    token->session=r->session;token->ticket=r->consumed;*bytes=s->bytes;
    s->state=EFM_SLOT_READER;r->reader_active=1;return 1;
}
int efm_ring_release(struct efm_dma_ring *r,struct efm_ring_token token) {
    if(token.session!=r->session)return 0;
    struct efm_ring_slot *s=&r->slots[token.ticket%r->depth];
    if(!r->reader_active || s->state!=EFM_SLOT_READER || s->ticket!=token.ticket || token.ticket!=r->consumed) {
        fail(r,EFM_RING_PROTOCOL);return 0;
    }
    s->state=EFM_SLOT_FREE;r->reader_active=0;++r->consumed;increment(&r->released_blocks);
    return r->state==EFM_RING_RUNNING;
}
void efm_ring_stop(struct efm_dma_ring *r) {
    if(r->state!=EFM_RING_OFF)r->state=EFM_RING_STOPPING;
}
int efm_ring_quiesced(struct efm_dma_ring *r,int hardware_stopped) {
    if(r->state!=EFM_RING_STOPPING || !hardware_stopped || r->reader_active)return 0;
    memset(r->slots,0,sizeof(r->slots));r->inflight=0;r->state=EFM_RING_OFF;return 1;
}
