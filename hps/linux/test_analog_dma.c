/* SPDX-License-Identifier: GPL-2.0-only */
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "analog_dma_core.h"
struct fake {an_u32 reg[20];unsigned writes;};
static an_u32 rd(void *p,unsigned w){return ((struct fake *)p)->reg[w];}
static void wr(void *p,unsigned w,an_u32 v){
 struct fake *f=p;f->writes++;
 if(w==1){if(v==1){f->reg[9]=f->reg[3];f->reg[10]=f->reg[4];f->reg[1]=3;f->reg[12]=2;f->reg[5]=f->reg[6]=0;}else f->reg[1]&=~2u;}
 else f->reg[w]=v;
}
static void init(struct fake *f,struct an_core *c){
 memset(f,0,sizeof(*f));memset(c,0,sizeof(*c));c->ctx=f;c->rd=rd;c->wr=wr;
 f->reg[0]=0x31444e41;f->reg[15]=0x10001;f->reg[7]=AN_BYTES;f->reg[8]=64;f->reg[1]=4;
}
static void start(struct fake *f,struct an_core *c){
 assert(an_start(c,0x100000,0x100000002ULL,7,39900000)==0);
 assert(f->reg[16]==7 && f->reg[18]==39900000);
 assert(an_ready(c)==-EAGAIN);assert(!c->ready);
 f->reg[12]=1;assert(an_ready(c)==0);
}
int main(void){
 struct fake f;struct an_core c;unsigned i,w;
 init(&f,&c);f.reg[15]=0;assert(an_start(&c,0x100000,1,0,0)==-ENODEV);assert(!f.writes);
 init(&f,&c);f.reg[12]=2;assert(an_start(&c,0x100000,1,0,0)==-EBUSY);
 init(&f,&c);f.reg[1]=260;assert(an_start(&c,0x100000,1,0,0)==-EBUSY);
 init(&f,&c);assert(an_start(&c,1,1,0,0)==-EINVAL);assert(an_start(&c,0xffffc000,1,0,0)==-EINVAL);
 init(&f,&c);start(&f,&c);assert(an_available(&c)==-EAGAIN);
 for(i=0;i<10000;i++){
  f.reg[5]=i+1;assert(an_available(&c)==1);w=f.writes;
  assert(an_available(&c)==1 && f.writes==w); /* failed user copy returns no credit */
  assert(an_commit(&c,0)==0);assert(f.reg[6]==i+1);
 }
 f.reg[5]++;assert(an_commit(&c,1)==0);assert(an_available(&c)==0);
 f.reg[5]++;assert(an_available(&c)==-EIO && c.failed);
 /* STOP does not manufacture quiescence or allow a stopped core restart. */
 assert(an_start(&c,0x100000,c.session+1,0,0)==-EBUSY);
 f.reg[1]=4;f.reg[12]=0;assert(an_start(&c,0x100000,c.session,0,0)==-EINVAL);
 assert(an_start(&c,0x100000,c.session+1,0,0)==0);assert(!c.failed);
 init(&f,&c);start(&f,&c);f.reg[5]=65;assert(an_available(&c)==-EIO);
 init(&f,&c);start(&f,&c);f.reg[6]=1;assert(an_available(&c)==-EIO);
 init(&f,&c);start(&f,&c);f.reg[5]=1;assert(an_available(&c)==1);
 f.reg[1]|=8|(13<<4);w=f.reg[6];assert(an_commit(&c,0)==-EIO && f.reg[6]==w);
 init(&f,&c);start(&f,&c);f.reg[9]++;assert(an_available(&c)==-EIO);
 init(&f,&c);start(&f,&c);f.reg[14]=3;assert(an_available(&c)==-EAGAIN);
 f.reg[1]=4;assert(an_available(&c)==0); /* empty only after whole path idle */
 init(&f,&c);start(&f,&c);f.reg[12]=12;assert(an_available(&c)==-EAGAIN); /* EOF/drain is not publication */
 init(&f,&c);start(&f,&c);c.consumed=0xfffffffeu;f.reg[6]=c.consumed;f.reg[5]=0xffffffffu;
 assert(an_commit(&c,0)==0);f.reg[5]=0;assert(an_available(&c)==-EIO); /* no wrap */
 init(&f,&c);start(&f,&c);f.reg[1]|=256;assert(an_available(&c)==-EIO);
 /* Recover only after actual quiescence; old unread ownership is invalidated by START. */
 init(&f,&c);f.reg[1]=28;f.reg[5]=1633;f.reg[6]=1569;f.reg[9]=7;c.session=7;c.consumed=1569;c.failed=1;
 assert(an_start(&c,0x100000,7,7,39900000)==-EINVAL);assert(!f.writes);
 assert(an_start(&c,0x100000,8,8,39900000)==0);assert(c.consumed==0&&!c.failed&&f.reg[5]==0&&f.reg[6]==0);
 assert(an_ready(&c)==-EAGAIN);f.reg[12]=1;assert(an_ready(&c)==0);
 puts("PASS analog DMA core: 10000 blocks plus startup, EOF, ownership and fault cases");return 0;
}
