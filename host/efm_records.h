/* Version1 EFM transport reader. Fixed storage; no allocation or platform ABI casts.
 * Every marker invalidates decoder acquisition, even when lost_mod32 is zero.
 * Counts describe presented EFM events; upstream RF loss may be unknown.
 * Coordinates describe causal RF endpoints, not calibrated PCM presentation time.
 */
#ifndef ENDGAME_EFM_RECORDS_H
#define ENDGAME_EFM_RECORDS_H
#include <stdint.h>
#include <stddef.h>
#include <string.h>
enum { EFM_DATA=1, EFM_RESET=2, EFM_BREAK=4, EFM_FAULT=8,
       EFM_OVERFLOW=16, EFM_BAD_EVENT=32, EFM_LOSS=64 };
struct efm_record { uint64_t source; uint32_t sequence, lost_mod32;
    uint16_t epoch; uint8_t flags,t,fraction; };
struct efm_reader { uint8_t partial[16]; unsigned used; int failed,have_epoch,have_time;
    uint32_t next_sequence; uint16_t epoch; uint64_t last_source; uint8_t last_fraction; };
typedef void (*efm_record_callback)(void *,const struct efm_record *);
static inline void efm_reader_init(struct efm_reader *r) { memset(r,0,sizeof(*r)); }
static inline uint64_t efm_le(const uint8_t *p,unsigned n) {
    uint64_t x=0; for(unsigned i=0;i<n;i++)x|=(uint64_t)p[i]<<(8*i); return x;
}
static inline int efm_record_parse(struct efm_reader *r,efm_record_callback cb,void *ctx) {
    const uint8_t *p=r->partial; struct efm_record e;
    e.t=p[0]&15; e.fraction=(p[0]>>4)&3; e.flags=p[1];
    e.epoch=(uint16_t)efm_le(p+2,2); e.sequence=(uint32_t)efm_le(p+4,4);
    e.source=efm_le(p+8,8); e.lost_mod32=0;
    if((p[0]>>6)!=1 || !e.flags || (e.flags&128))return -1;
    if(e.flags==EFM_DATA) {
        if(!r->have_epoch || e.epoch!=r->epoch || e.sequence!=r->next_sequence || e.t<3 || e.t>11)return -1;
        if(r->have_time && (e.source<r->last_source || (e.source==r->last_source && e.fraction<r->last_fraction)))return -1;
        r->next_sequence++; r->last_source=e.source; r->last_fraction=e.fraction; r->have_time=1;
    } else {
        if((e.flags&EFM_DATA) || !(e.flags&62) || e.t || e.fraction)return -1;
        if(e.flags&EFM_RESET) {
            if(e.epoch!=0)return -1;
            r->next_sequence=0;
        } else if(!r->have_epoch || e.epoch!=(uint16_t)(r->epoch+1))return -1;
        e.lost_mod32=e.sequence-r->next_sequence;
        if(e.lost_mod32 && !(e.flags&EFM_LOSS))return -1;
        r->next_sequence=e.sequence; r->epoch=e.epoch; r->have_epoch=1; r->have_time=0;
    }
    if(cb)cb(ctx,&e);
    return 0;
}
static inline int efm_reader_feed(struct efm_reader *r,const uint8_t *data,size_t bytes,
                                  efm_record_callback cb,void *ctx) {
    if(r->failed)return -1;
    while(bytes) {
        size_t n=16-r->used;if(n>bytes)n=bytes;
        memcpy(r->partial+r->used,data,n);r->used+=(unsigned)n;data+=n;bytes-=n;
        if(r->used==16) {r->used=0;if(efm_record_parse(r,cb,ctx)){r->failed=1;return -1;}}
    }
    return 0;
}
static inline int efm_reader_finish(struct efm_reader *r) {
    if(r->used)r->failed=1;
    return r->failed?-1:0;
}
#endif
