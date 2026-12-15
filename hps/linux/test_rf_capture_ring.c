/* SPDX-License-Identifier: GPL-2.0-only */
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "rf_capture_ring.h"

struct model {
 struct rc_ring c;
 rc_u32 address,words,tag,pending_tag,active_tag,complete_tag,complete_words,error;
 unsigned cpu_syncs,device_syncs,acks,cancels,stops;
 int active,complete,done,csr_error,dma_error;
 unsigned owner[RC_SLOTS];
};
static void dispatch(struct model *m)
{
 if(m->active && !m->active_tag && !m->complete && m->pending_tag) {
  m->active_tag=m->pending_tag;m->pending_tag=0;
 }
}
static rc_u32 rd(void *ctx,unsigned off)
{
 struct model *m=ctx;
 if(off==64)return RC_ID;
 if(off==68)return RC_VERSION;
 if(off==24) {
  dispatch(m);
  return (rc_u32)m->active | (m->pending_tag?2u:0u) |
   (m->complete?4u:0u) | (m->dma_error?8u:0u) | (m->done?16u:0u) |
   (m->csr_error?32u:0u) |
   ((!m->active && !m->active_tag && !m->complete && !m->dma_error)?64u:0u);
 }
 if(off==28)return m->complete_tag;
 if(off==32)return m->complete_words;
 if(off==36)return m->error;
 return 0;
}
static void wr(void *ctx,unsigned off,rc_u32 value)
{
 struct model *m=ctx;
 if(off==4){m->address=value;return;}
 if(off==8){m->words=value;return;}
 if(off==12){m->tag=value;return;}
 if(off!=0)return;
 if(value==1){assert(!m->active);m->active=1;m->done=0;return;}
 if(value==2){m->stops++;return;}
 if(value==4) {
  assert(!m->pending_tag);
  assert(m->words==RC_BYTES/8);
  assert(m->address==m->c.base+((m->tag-1)%RC_SLOTS)*RC_BYTES);
  assert(m->c.slots[(m->tag-1)%RC_SLOTS].state==RC_HW);
  m->pending_tag=m->tag;return;
 }
 if(value==8){assert(m->complete);m->complete=0;m->acks++;return;}
 if(value==16){assert(m->done && !m->active_tag);m->pending_tag=0;m->cancels++;return;}
 if(value==64){m->done=0;return;}
 assert(0);
}
static void cpu_sync(void *ctx,unsigned slot)
{
 struct model *m=ctx;
 assert(m->complete && m->complete_tag==m->c.slots[slot].tag);
 assert(m->owner[slot]==1);m->owner[slot]=2;m->cpu_syncs++;
}
static void device_sync(void *ctx,unsigned slot)
{
 struct model *m=ctx;
 assert(m->c.slots[slot].state==RC_FREE);
 m->owner[slot]=1;m->device_syncs++;
}
static void init(struct model *m)
{
 memset(m,0,sizeof(*m));m->c.ctx=m;m->c.rd=rd;m->c.wr=wr;
 m->c.sync_cpu=cpu_sync;m->c.sync_device=device_sync;
}
static void start(struct model *m)
{
 init(m);assert(rc_start(&m->c,0x80000000,123)==0);
 assert(rc_service(&m->c)==0);
}
static void complete(struct model *m,unsigned words)
{
 dispatch(m);assert(m->active_tag && !m->complete);
 m->complete_tag=m->active_tag;m->active_tag=0;
 m->complete_words=words;m->complete=1;
}
int main(void)
{
 struct model m;
 unsigned slot,n;rc_u32 bytes,tag;
 start(&m);
 for(n=0;n<RC_SLOTS;n++) {
  complete(&m,RC_BYTES/8);assert(rc_service(&m.c)==0);
 }
 assert(m.c.submitted==RC_SLOTS && m.cpu_syncs==RC_SLOTS);
 for(n=0;n<100;n++)assert(rc_service(&m.c)==0);
 assert(m.c.submitted==RC_SLOTS); /* no overwrite during blocked network */
 assert(rc_peek(&m.c,&slot,&bytes,&tag)==1 && slot==0 && bytes==RC_BYTES && tag==1);
 assert(m.c.slots[0].state==RC_READER);
 assert(rc_peek(&m.c,&slot,&bytes,&tag)==-EBUSY);
 assert(rc_commit(&m.c,tag)==0);
 assert(rc_service(&m.c)==0 && m.c.submitted==RC_SLOTS+1);
 assert(m.c.slots[0].state==RC_HW);

 /* Unlocked reader copy: while slot 0 is in RC_READER, IRQ servicing continues
  * completing and submitting subsequent slots without touching slot 0. */
 start(&m);
 complete(&m,RC_BYTES/8);
 assert(rc_peek(&m.c,&slot,&bytes,&tag)==1 && slot==0 && tag==1);
 assert(m.c.slots[0].state==RC_READER);
 complete(&m,RC_BYTES/8);assert(rc_service(&m.c)==0);
 assert(m.c.slots[0].state==RC_READER && m.c.slots[1].state==RC_READY && m.c.submitted==4);
 assert(rc_commit(&m.c,tag)==0 && m.c.slots[0].state==RC_FREE);
 assert(rc_peek(&m.c,&slot,&bytes,&tag)==1 && slot==1 && tag==2);
 assert(rc_fail(&m.c)==-EIO && m.c.slots[1].state==RC_READER); /* copy failure quarantines */

 /* No completion before B: pending source does not grant CPU ownership. */
 start(&m);
 for(n=0;n<100;n++)assert(rc_peek(&m.c,&slot,&bytes,&tag)==-EAGAIN);
 assert(m.cpu_syncs==0 && m.c.completed==0);
 complete(&m,17);assert(rc_peek(&m.c,&slot,&bytes,&tag)==1 && bytes==136);
 assert(rc_commit(&m.c,tag)==0);
 assert(rc_commit(&m.c,tag)==-EIO && m.c.failed); /* duplicate release */

 start(&m);complete(&m,RC_BYTES/8+1);
 assert(rc_service(&m.c)==-EIO && !m.cpu_syncs && !m.acks);
 start(&m);complete(&m,17);m.complete_tag++;
 assert(rc_service(&m.c)==-EIO && !m.cpu_syncs && !m.acks);
 start(&m);complete(&m,17);m.error=2;
 assert(rc_service(&m.c)==-EIO && !m.cpu_syncs && !m.acks);
 start(&m);m.dma_error=1;
 assert(rc_service(&m.c)==-EIO && m.c.slots[0].state==RC_HW);
 start(&m);complete(&m,17);assert(rc_service(&m.c)==0);
 assert(rc_fail(&m.c)==-EIO && m.c.slots[0].state==RC_READY); /* copy failure */

 /* Final short descriptor followed by unused speculative pending buffer. */
 start(&m);assert(rc_stop(&m.c)==0);assert(rc_stop(&m.c)==0 && m.stops==1);
 complete(&m,17);
 m.active=0; /* completed capture; controller waits for ACK before done */
 assert(rc_service(&m.c)==0);
 m.done=1;
 assert(rc_service(&m.c)==0 && m.c.ended && m.c.submitted==m.c.completed);
 assert(m.cancels==1 && m.c.slots[1].state==RC_FREE);
 assert(rc_peek(&m.c,&slot,&bytes,&tag)==1 && bytes==136);
 assert(rc_commit(&m.c,tag)==0);
 assert(rc_peek(&m.c,&slot,&bytes,&tag)==0);

 init(&m);assert(rc_start(&m.c,0xfffff000,1)==-EINVAL);
 init(&m);assert(rc_start(&m.c,0x80000001,1)==-EINVAL);
 init(&m);assert(rc_start(&m.c,0x80000000,0)==-EINVAL);
 start(&m);assert(rc_start(&m.c,0x80000000,124)==-EBUSY);
 puts("PASS RF ring ownership: wrap, blocked consumer, B fence, cache handoff, bad completion, stop and quarantine");
 return 0;
}
