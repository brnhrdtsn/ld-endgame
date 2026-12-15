/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef ANALOG_DMA_CORE_H
#define ANALOG_DMA_CORE_H
#ifdef __KERNEL__
#include <linux/types.h>
#include <linux/errno.h>
typedef u32 an_u32;
typedef u64 an_u64;
#else
#include <stdint.h>
#include <errno.h>
typedef uint32_t an_u32;
typedef uint64_t an_u64;
#endif
#define AN_BYTES 16384u
#define AN_SLOTS 64u
#define AN_RING (AN_BYTES * AN_SLOTS)
/* Serialized by driver mutex. Registers use WORD indices. */
struct an_core {
 void *ctx;
 an_u32 (*rd)(void *, unsigned);
 void (*wr)(void *, unsigned, an_u32);
 an_u64 session;
 an_u32 consumed, format;
 int rf_ended,pending_rf;
 int started, ready, failed, ended;
};
static inline an_u32 an_read(struct an_core *c,unsigned w){return c->rd(c->ctx,w);}
static inline void an_write(struct an_core *c,unsigned w,an_u32 v){c->wr(c->ctx,w,v);}
static inline an_u64 an_session(struct an_core *c){return (an_u64)an_read(c,10)<<32|an_read(c,9);}
/* One ring/driver; an explicit start selects the payload accepted by this image. */
static inline an_u32 an_format(struct an_core *c){
 an_u32 id=an_read(c,0),version=an_read(c,15);
 if(version==0x10001&&id==0x31444e41)return 0x31414e41;
 if(version==0x10001&&id==0x31545341)return 0x31485341;
 if(version==0x10002&&id==0x31545345)return 0x31485345;
 if(id==0x31545355&&an_read(c,21)==0x00010003){
  if(version==0x10001)return 0x31485341;
  if(version==0x10002)return 0x31485345;
 }
 return 0;
}
static inline int an_identity(struct an_core *c){return an_format(c)!=0 && an_read(c,7)==AN_BYTES && an_read(c,8)==AN_SLOTS;}
static inline void an_stop(struct an_core *c){an_write(c,1,2);c->ready=0;c->started=0;}
static inline int an_fail(struct an_core *c){c->failed=1;an_stop(c);return -EIO;}
/* Caller keeps RF stopped until an_ready succeeds. No automatic source release. */
static inline int an_start_format(struct an_core *c,an_u32 base,an_u64 session,an_u64 epoch,an_u64 origin,an_u32 format){
 an_u32 status=an_read(c,1);
 int selectable=an_read(c,0)==0x31545355;
 if(!an_identity(c))return -ENODEV;
 if(selectable){if(format!=0x31485341&&format!=0x31485345)return -EPROTONOSUPPORT;}
 else if(!format || an_format(c)!=format)return -EPROTONOSUPPORT;
 if(c->started || !(status&4) || (status&256) || (an_read(c,12)&2))return -EBUSY;
 if((base&(AN_BYTES-1)) || base>0xfff00000u || !session || session<=an_session(c) || session<=c->session)return -EINVAL;
 if(selectable){
  an_u32 mode=format==0x31485345;
  an_write(c,20,mode);
  if((an_read(c,20)&1)!=mode)return an_fail(c);
 }
 an_write(c,2,base);an_write(c,3,(an_u32)session);an_write(c,4,(an_u32)(session>>32));
 an_write(c,16,(an_u32)epoch);an_write(c,17,(an_u32)(epoch>>32));
 an_write(c,18,(an_u32)origin);an_write(c,19,(an_u32)(origin>>32));
 c->format=format;c->rf_ended=c->pending_rf=0;
 c->session=session;c->consumed=0;c->failed=0;c->ended=0;c->ready=0;c->started=1;
 an_write(c,1,1);return 0;
}
static inline int an_start(struct an_core *c,an_u32 base,an_u64 session,an_u64 epoch,an_u64 origin){return an_start_format(c,base,session,epoch,origin,0x31414e41);}
static inline int an_ready(struct an_core *c){
 an_u32 status,front;
 if(c->failed || !c->started)return -EIO;
 status=an_read(c,1);front=an_read(c,12);
 if((status&264) || an_session(c)!=c->session)return an_fail(c);
 if(!(status&2) || (front&3)!=1)return -EAGAIN;
 if(an_format(c)!=c->format)return an_fail(c);
 c->ready=1;return 0;
}
/* Recheck around copying; DMA visibility is handled by the kernel wrapper. */
static inline int an_available(struct an_core *c){
 an_u32 produced,status;
 if(c->failed || !c->started || !c->ready)return -EIO;
 status=an_read(c,1);
 if((status&264) || an_session(c)!=c->session || an_format(c)!=c->format)return an_fail(c);
 produced=an_read(c,5);
 if(produced<c->consumed || produced-c->consumed>AN_SLOTS || an_read(c,6)!=c->consumed)return an_fail(c);
 if(c->ended)return produced==c->consumed?0:an_fail(c);
 if(produced!=c->consumed)return 1;
 if(c->format==0x31414e41 && (an_read(c,14)&3)==3 && (status&4)){c->ended=1;return 0;}
 return -EAGAIN;
}
static inline int an_commit(struct an_core *c,int last){
 if(an_available(c)!=1)return an_fail(c);
 if(c->consumed==0xffffffffu)return an_fail(c);
 an_write(c,6,++c->consumed);c->ended=last;c->rf_ended=c->pending_rf;return 0;
}
/* Minimal kernel transport checks; full sample/provenance checks stay in Reader. */
static inline an_u64 an_le(const unsigned char *p,unsigned n){an_u64 v=0;unsigned i;for(i=0;i<n;i++)v|=(an_u64)p[i]<<(8*i);return v;}
static inline int an_header(struct an_core *c,const unsigned char *p){
 if(an_le(p,4)!=c->format || an_le(p+4,2)!=1 || (an_le(p+6,2)&~3ULL) ||
    an_le(p+8,8)!=c->session || an_le(p+16,8)!=c->consumed)return an_fail(c);
 if(c->format==0x31485341 || c->format==0x31485345){
  int digital=c->format==0x31485345;
  unsigned at=64,used=(unsigned)an_le(p+48,4),records=0,samples=0;
  int rf=c->rf_ended,end=0;
  if(an_le(p+52,4)!=(digital?0x10002u:0x10001u) || used<8 || used>16320 || (used&7) ||
     !!(p[6]&1)!=(c->consumed==0))return an_fail(c);
  while(at<64+used){
   unsigned kind=(unsigned)an_le(p+at,2),bytes=(unsigned)an_le(p+at+4,4),padded;
   if(an_le(p+at+2,2)||bytes>16312||end)return an_fail(c);
   padded=(bytes+7)&~7u;if(8+padded>64+used-at)return an_fail(c);
   if(kind==(digital?5u:1u)){unsigned width=digital?16u:4u;if(rf||!bytes||(bytes%width))return an_fail(c);samples+=bytes/width;}
   else if(kind==2){if(bytes!=56)return an_fail(c);}
   else if(kind==3){if(bytes||rf)return an_fail(c);rf=1;}
   else if(kind==4){if(bytes||!rf)return an_fail(c);end=1;}
   else return an_fail(c);
   at+=8+padded;records++;
  }
  if(records!=an_le(p+56,4)||samples!=an_le(p+60,4)||end!=!!(p[6]&2))return an_fail(c);
  c->pending_rf=rf;
 }
 return !!(p[6]&2);
}
#endif
