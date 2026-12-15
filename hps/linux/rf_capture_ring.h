/* SPDX-License-Identifier: GPL-2.0-only */
/* Experimental continuous RF DMA ownership core. Serialized by driver mutex.
 * Register offsets are BYTES. No user-provided DMA addresses or reset command. */
#ifndef RF_CAPTURE_RING_H
#define RF_CAPTURE_RING_H
#ifdef __KERNEL__
#include <linux/types.h>
#include <linux/errno.h>
typedef u32 rc_u32;
typedef u64 rc_u64;
#else
#include <stdint.h>
#include <errno.h>
typedef uint32_t rc_u32;
typedef uint64_t rc_u64;
#endif

#define RC_SLOTS 16u
#define RC_BYTES 262144u
#define RC_RING_BYTES (RC_SLOTS * RC_BYTES)
#define RC_ID 0x31454352u /* RCE1 */
#define RC_VERSION 0x00010000u
#define RC_FREE 0u
#define RC_HW 1u
#define RC_READY 2u
#define RC_READER 3u

struct rc_slot { rc_u32 state, bytes, tag; };
struct rc_ring {
 void *ctx;
 rc_u32 (*rd)(void *, unsigned);
 void (*wr)(void *, unsigned, rc_u32);
 void (*sync_cpu)(void *, unsigned);
 void (*sync_device)(void *, unsigned);
 struct rc_slot slots[RC_SLOTS];
 rc_u32 base, submitted, completed, consumed;
 rc_u64 session;
 int started, stopping, failed, ended;
};

static inline int rc_fail(struct rc_ring *c)
{
 c->failed=1;
 if(c->started && !c->stopping && (c->rd(c->ctx,24)&1u)) {
  c->wr(c->ctx,0,2); c->stopping=1;
 }
 /* No buffers change ownership here. Outstanding DMA remains mapped. */
 return -EIO;
}

static inline int rc_identity(struct rc_ring *c)
{
 return c->rd(c->ctx,64)==RC_ID && c->rd(c->ctx,68)==RC_VERSION;
}

static inline int rc_submit(struct rc_ring *c)
{
 unsigned slot=c->submitted%RC_SLOTS;
 rc_u32 status=c->rd(c->ctx,24);
 if(c->failed || (status&40u)) return rc_fail(c);
 if((status&2u) || c->ended || c->slots[slot].state!=RC_FREE) return 0;
 if(c->submitted==0xffffffffu) return rc_fail(c);
 c->sync_device(c->ctx,slot);
 c->slots[slot].state=RC_HW;
 c->slots[slot].tag=c->submitted+1u;
 c->slots[slot].bytes=0;
 c->wr(c->ctx,4,c->base+slot*RC_BYTES);
 c->wr(c->ctx,8,RC_BYTES/8u);
 c->wr(c->ctx,12,c->slots[slot].tag);
 c->wr(c->ctx,0,4);
 ++c->submitted;
 if(c->rd(c->ctx,24)&40u) return rc_fail(c);
 return 1;
}

static inline int rc_start(struct rc_ring *c,rc_u32 base,rc_u64 session)
{
 unsigned n;
 rc_u32 status=c->rd(c->ctx,24);
 if(!rc_identity(c)) return -ENODEV;
 if(c->failed || c->started || (status&47u) || !(status&64u)) return -EBUSY;
 if(!session || session<=c->session || (base&4095u) ||
    (rc_u64)base+RC_RING_BYTES>0x100000000ULL) return -EINVAL;
 for(n=0;n<RC_SLOTS;n++) if(c->slots[n].state!=RC_FREE) return -EBUSY;
 c->base=base;c->session=session;
 c->submitted=c->completed=c->consumed=0;
 c->stopping=c->ended=0;
 c->wr(c->ctx,16,(rc_u32)session);
 c->wr(c->ctx,20,(rc_u32)(session>>32));
 if(rc_submit(c)!=1) return rc_fail(c);
 c->started=1;
 c->wr(c->ctx,0,1);
 if(c->rd(c->ctx,24)&40u) return rc_fail(c);
 return 0;
}

static inline int rc_stop(struct rc_ring *c)
{
 if(c->failed || !c->started) return -EIO;
 if(!c->stopping && !c->ended) {
  c->wr(c->ctx,0,2);c->stopping=1;
 }
 return 0;
}

static inline int rc_service(struct rc_ring *c)
{
 rc_u32 status,tag,words;
 unsigned slot;
 if(c->failed || !c->started) return -EIO;
 if(!rc_identity(c)) return rc_fail(c);
 if(c->ended) return 0;
 status=c->rd(c->ctx,24);
 if(status&40u) return rc_fail(c);
 if(status&4u) {
  slot=c->completed%RC_SLOTS;
  tag=c->rd(c->ctx,28);words=c->rd(c->ctx,32);
  if(c->completed>=c->submitted || c->slots[slot].state!=RC_HW ||
     tag!=c->completed+1u || tag!=c->slots[slot].tag ||
     words>RC_BYTES/8u || c->rd(c->ctx,36)!=0) return rc_fail(c);
  /* Completion is held by hardware until ACK; writes have received B. */
  c->sync_cpu(c->ctx,slot);
  c->slots[slot].bytes=words*8u;c->slots[slot].state=RC_READY;
  c->wr(c->ctx,0,8);++c->completed;
  status=c->rd(c->ctx,24);
  if(status&40u) return rc_fail(c);
 }
 if(status&16u) {
  if(status&1u) return rc_fail(c);
  if(status&2u) {
   /* At session_done no active/completed DMA remains: one speculative pending
    * descriptor can be cancelled. Its memory must not contain capture data. */
   slot=c->completed%RC_SLOTS;
   if(c->submitted!=c->completed+1u || c->slots[slot].state!=RC_HW)
    return rc_fail(c);
   c->wr(c->ctx,0,16);
   if(c->rd(c->ctx,24)&42u) return rc_fail(c);
   c->slots[slot].state=RC_FREE;--c->submitted;
  }
  if(c->submitted!=c->completed) return rc_fail(c);
  c->ended=1;c->wr(c->ctx,0,64);
  return 0;
 }
 return rc_submit(c)<0?-EIO:0;
}

/* The wrapper claims only this completed slot (RC_READER), copies outside the
 * service lock, then commits after successful copy_to_user. A short/failed user
 * copy must fail the session, not replay bytes or return the slot to RC_FREE. */
static inline int rc_peek(struct rc_ring *c,unsigned *slot,rc_u32 *bytes,rc_u32 *tag)
{
 if(rc_service(c)<0) return -EIO;
 *slot=c->consumed%RC_SLOTS;
 if(c->consumed==c->completed) return c->ended?0:-EAGAIN;
 if(c->slots[*slot].state==RC_READER) return -EBUSY;
 if(c->slots[*slot].state!=RC_READY) return rc_fail(c);
 c->slots[*slot].state=RC_READER;
 *bytes=c->slots[*slot].bytes;*tag=c->slots[*slot].tag;
 return 1;
}

static inline int rc_commit(struct rc_ring *c,rc_u32 tag)
{
 unsigned slot=c->consumed%RC_SLOTS;
 if(c->failed || c->consumed==c->completed ||
    c->slots[slot].state!=RC_READER || tag!=c->slots[slot].tag) return rc_fail(c);
 c->slots[slot].state=RC_FREE;++c->consumed;
 return 0;
}
#endif
