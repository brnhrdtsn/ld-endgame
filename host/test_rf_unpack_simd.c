#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <assert.h>
#include <stdio.h>
int rf_stream_unpack(const uint8_t*,size_t,uint8_t*,size_t);
int main(void){uint32_t state=19;unsigned tests=0;
 for(size_t groups=1;groups<=1030;groups+=groups<34?1:17)for(unsigned off=0;off<16;off++){
  size_t bytes=groups*5,n=groups*8;uint8_t *raw=malloc(bytes+32),*buf=malloc(n+48);assert(raw&&buf);uint8_t *src=raw+off,*dst=buf+16+(off%4);
  for(size_t i=0;i<bytes;i++){state=state*1664525+1013904223;src[i]=state>>24;}
  memset(buf,0xa5,n+48);assert(rf_stream_unpack(src,bytes,dst,n)==0);
  for(size_t sample=0;sample<groups*4;sample++){unsigned v=0;for(unsigned b=0;b<10;b++){size_t bit=sample*10+b;v=(v<<1)|((src[bit/8]>>(7-bit%8))&1);}assert(dst[sample*2]==(v&255)&&dst[sample*2+1]==v>>8);}
  for(size_t i=0;i<(size_t)(dst-buf);i++)assert(buf[i]==0xa5);for(size_t i=dst-buf+n;i<n+48;i++)assert(buf[i]==0xa5);
  memset(buf,0xa5,n+48);assert(rf_stream_unpack(src,bytes,dst,n-1)==-1);for(size_t i=0;i<n+48;i++)assert(buf[i]==0xa5);
  assert(rf_stream_unpack(src,bytes-1,dst,n)==-1);free(raw);free(buf);tests++;
 }
 assert(rf_stream_unpack(NULL,5,NULL,8)==-1);printf("PASS RF SIMD bit oracle alignment/tail/bounds cases=%u\n",tests);
}
