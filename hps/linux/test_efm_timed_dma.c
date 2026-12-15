#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "analog_dma_core.h"
struct fake {an_u32 r[20];unsigned writes;};
static an_u32 rd(void *p,unsigned w){return ((struct fake*)p)->r[w];}
static void wr(void *p,unsigned w,an_u32 v){struct fake*f=p;f->writes++;if(w==1){if(v==1){f->r[9]=f->r[3];f->r[10]=f->r[4];f->r[1]=3;f->r[12]=1;}else f->r[1]&=~2u;}else f->r[w]=v;}
static void put(unsigned char*p,unsigned at,an_u64 v,unsigned n){for(unsigned i=0;i<n;i++)p[at+i]=(unsigned char)(v>>(i*8));}
static void init(struct fake*f,struct an_core*c){memset(f,0,sizeof(*f));memset(c,0,sizeof(*c));c->ctx=f;c->rd=rd;c->wr=wr;f->r[0]=0x31545345;f->r[15]=0x10002;f->r[7]=AN_BYTES;f->r[8]=64;f->r[1]=4;}
static void header(unsigned char*p,unsigned seq,unsigned flags,unsigned used,unsigned count){memset(p,0,AN_BYTES);put(p,0,0x31485345,4);put(p,4,1,2);put(p,6,flags,2);put(p,8,1,8);put(p,16,seq,8);put(p,48,used,4);put(p,52,0x10002,4);put(p,56,count,4);}
int main(void){struct fake f;struct an_core c;unsigned char p[AN_BYTES];
 init(&f,&c);assert(an_start(&c,0x100000,1,7,0)==-EPROTONOSUPPORT&&!f.writes);
 f.r[0]=0x31444e41;f.r[15]=0x10001;assert(an_start_format(&c,0x100000,1,7,0,0x31485345)==-EPROTONOSUPPORT&&!f.writes);
 f.r[0]=0x31545345;f.r[15]=0x10002;assert(an_start_format(&c,0x100000,1,7,0,0x31485345)==0);assert(an_ready(&c)==0);
 // Hardware RF EOF/drain must not terminate the shared stream, even if idle.
 f.r[14]=3;f.r[1]=4;assert(an_available(&c)==-EAGAIN);f.r[1]=3;
 header(p,0,1,8,1);put(p,64,3,2);f.r[5]=1;assert(an_header(&c,p)==0);
 assert(!c.rf_ended);assert(an_header(&c,p)==0); // copy retry is side-effect free for committed state
 assert(an_commit(&c,0)==0&&c.rf_ended);assert(an_available(&c)==-EAGAIN);
 header(p,1,0,64,1);put(p,64,2,2);put(p,68,56,4);f.r[5]=2;assert(an_header(&c,p)==0);assert(an_commit(&c,0)==0);
 header(p,2,2,8,1);put(p,64,4,2);f.r[5]=3;assert(an_header(&c,p)==1);assert(an_commit(&c,1)==0);assert(an_available(&c)==0);
 f.r[5]++;assert(an_available(&c)==-EIO);
 for(unsigned mutation=0;mutation<8;mutation++){
  init(&f,&c);assert(an_start_format(&c,0x100000,1,7,0,0x31485345)==0);assert(an_ready(&c)==0);f.r[5]=1;
  header(p,0,3,16,2);put(p,64,3,2);put(p,72,4,2);
  switch(mutation){case 0:put(p,64,4,2);break;case 1:put(p,72,3,2);break;case 2:put(p,48,16328,4);break;case 3:put(p,52,2,4);break;case 4:put(p,56,1,4);break;case 5:put(p,68,0xffffffffu,4);break;case 6:put(p,6,1,2);break;case 7:put(p,72,1,2);put(p,76,4,4);break;}
  assert(an_header(&c,p)==-EIO&&f.r[6]==0);
 }
 // Complete EFM records only; analog payloads and truncated records reject.
 for(unsigned mutation=0;mutation<4;mutation++){
  init(&f,&c);assert(an_start_format(&c,0x100000,1,7,0,0x31485345)==0);assert(an_ready(&c)==0);f.r[5]=1;
  header(p,0,1,24,1);put(p,64,5,2);put(p,68,16,4);put(p,60,1,4);
  if(mutation==1)put(p,64,1,2);
  if(mutation==2)put(p,68,15,4);
  if(mutation==3)put(p,60,2,4);
  if(mutation==0){assert(an_header(&c,p)==0);assert(an_commit(&c,0)==0&&f.r[6]==1);}
  else assert(an_header(&c,p)==-EIO&&f.r[6]==0);
 }
 puts("PASS ESH1 driver: explicit negotiation, RF/timing tail, final EOF, retries, 8 malformed cases");
}
