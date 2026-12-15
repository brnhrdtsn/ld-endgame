#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "analog_dma_core.h"
struct fake {an_u32 r[22];unsigned writes;int drop_stage,wrong_active;};
static an_u32 rd(void*p,unsigned w){assert(w<22);return ((struct fake*)p)->r[w];}
static void wr(void*p,unsigned w,an_u32 v){struct fake*f=p;assert(w<22);f->writes++;
 if(w==20){if(!f->drop_stage)f->r[w]=(f->r[w]&2)|(v&1);}
 else if(w==1){if(v==1){unsigned mode=f->r[20]&1;if(f->wrong_active)mode=!mode;f->r[20]=(mode<<1)|(f->r[20]&1);f->r[15]=mode?0x10002:0x10001;f->r[9]=f->r[3];f->r[10]=f->r[4];f->r[1]=3;f->r[12]=1;f->r[5]=f->r[6]=0;}else f->r[1]=4;}
 else f->r[w]=v;
}
static void init(struct fake*f,struct an_core*c){memset(f,0,sizeof(*f));memset(c,0,sizeof(*c));c->ctx=f;c->rd=rd;c->wr=wr;f->r[0]=0x31545355;f->r[15]=0x10001;f->r[21]=0x10003;f->r[7]=AN_BYTES;f->r[8]=AN_SLOTS;f->r[1]=4;}
int main(void){struct fake f;struct an_core c;init(&f,&c);
 for(unsigned n=1;n<=20;n++){an_u32 format=n&1?0x31485345:0x31485341;
  assert(an_start_format(&c,0x100000,n,n,39900000,format)==0&&an_ready(&c)==0);
  assert(c.format==format&&an_format(&c)==format);unsigned before=f.writes;
  assert(an_start_format(&c,0x100000,n+1,n+1,39900000,format)==-EBUSY&&f.writes==before);
  an_stop(&c);before=f.writes;assert(an_start_format(&c,0x100000,n,n,39900000,format)==-EINVAL&&f.writes==before);
 }
 init(&f,&c);assert(an_start(&c,0x100000,1,1,0)==-EPROTONOSUPPORT&&!f.writes);
 f.r[21]=3;assert(an_start_format(&c,0x100000,1,1,0,0x31485345)==-ENODEV&&!f.writes);
 init(&f,&c);f.drop_stage=1;assert(an_start_format(&c,0x100000,1,1,0,0x31485345)==-EIO&&c.failed&&!c.started);
 init(&f,&c);f.wrong_active=1;assert(an_start_format(&c,0x100000,1,1,0,0x31485345)==0);assert(an_ready(&c)==-EIO&&c.failed);
 init(&f,&c);assert(an_start_format(&c,0x100000,1,1,0,0x31485345)==0&&an_ready(&c)==0);f.r[15]=0x10001;assert(an_available(&c)==-EIO&&c.failed);
 puts("PASS SELECTED_DMA alternating_sessions=20 busy/stale/format/capability/readback guards");
}
