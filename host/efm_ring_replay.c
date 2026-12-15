/* SPDX-License-Identifier: GPL-3.0-or-later
 * Functional payload replay. Simulated producer timing, no device access.
 */
#include "efm_dma_ring.h"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static uint8_t scratch[EFM_RING_BLOCK_BYTES];
static uint8_t payload[EFM_RING_SLOTS][EFM_RING_BLOCK_BYTES];
static uint64_t le64(const uint8_t *p) {uint64_t v=0;for(unsigned i=0;i<8;i++)v|=(uint64_t)p[i]<<(8*i);return v;}
static void require(int good) {if(!good){fputs("ring replay contract failed\n",stderr);exit(2);}}
static void new_session(struct efm_dma_ring *r) {efm_ring_stop(r);require(efm_ring_quiesced(r,1));require(efm_ring_start(r));}
/* Returns fault status; output is only the committed prefix of this session. */
static int replay(struct efm_dma_ring *r,const char *input,const char *output,uint64_t stall_start,uint64_t stall_length,uint64_t period) {
    FILE *in=fopen(input,"rb"),*out=fopen(output,"wb");require(in && out);
    require(!fseek(in,0,SEEK_END));long file_length=ftell(in);require(file_length>=0 && file_length%16==0);rewind(in);
    uint64_t input_left=(uint64_t)file_length;
    struct efm_ring_token dma={0},reader={0};unsigned w=0,rd=0;size_t n=0,read_bytes=0;
    int producing=0,reading=0,eof=0;uint64_t due=0,remaining=0,seen=0,base=UINT64_C(1)<<63;
    for(uint64_t now=0;now<10000000000ULL;now+=1000) {
        if(!producing && !input_left)eof=1;
        if(!producing && !eof) {
            /* Reserve before exposing destination to simulated DMA. */
            if(!efm_ring_issue(r,&dma,&w))break;
            size_t expected=input_left<EFM_RING_BLOCK_BYTES?(size_t)input_left:EFM_RING_BLOCK_BYTES;
            n=fread(payload[w],1,expected,in);require(n==expected && !ferror(in));input_left-=n;
            require(n%16==0);uint64_t src=le64(payload[w]+n-8);require(src>=base);
            due=(src-base)*25+((payload[w][n-16]>>4)&3)*25/4;
            producing=1;
        }
        if(producing && now>=due) {require(efm_ring_complete(r,dma,n,1));producing=0;}
        uint64_t phase=period?now%period:now;
        int stalled=phase>=stall_start && phase<stall_start+stall_length;
        if(!stalled) {
            if(reading) {
                if(remaining>1000)remaining-=1000;
                else {
                    memcpy(scratch,payload[rd],read_bytes);require(efm_ring_release(r,reader));
                    require(fwrite(scratch,1,read_bytes,out)==read_bytes);seen+=read_bytes;reading=0;
                }
            }
            if(!reading && efm_ring_acquire(r,&reader,&rd,&read_bytes)) {
                reading=1;
                /* Conservative2.52105M events/s:1.75x the clean3T maximum. */
                remaining=(read_bytes/16*1000000000ULL+2521050-1)/2521050;
            }
        }
        if(eof && !reading && r->consumed==r->published)break;
        require(now<9999999000ULL);
    }
    int fault=r->state==EFM_RING_FAULT;
    if(reading)require(efm_ring_release(r,reader)==!fault);
    require(!fclose(in));require(!fclose(out));
    printf("SESSION %llu bytes=%llu high_water=%u fault=%d unknown_loss=%d\n",(unsigned long long)r->session,(unsigned long long)seen,r->high_water,fault,r->loss_unknown);
    return fault;
}
int main(int argc,char **argv) {
    if(argc!=4)return 2;
    struct efm_dma_ring r;require(efm_ring_init(&r,64));require(efm_ring_start(&r));
    /* Existing data followed by a100ms CPU outage must quarantine rather than overwrite. */
    require(replay(&r,argv[1],argv[2],500000000,100000000,0));
    struct efm_ring_token stale={r.session,0};new_session(&r);
    require(!efm_ring_complete(&r,stale,16,1));require(r.state==EFM_RING_RUNNING);
    require(!replay(&r,argv[1],argv[3],0,40000000,100000000));
    new_session(&r);puts("PASS real records after overflow/quiesced restart and repeated40ms stalls");return 0;
}
