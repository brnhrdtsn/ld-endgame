/* Exact bounded uint16-to-packed10 conversion with independent CRC checking. */
#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
static uint32_t table[256];
int main(int argc,char **argv){
 if(argc!=4){fprintf(stderr,"usage: snapshot-pack INPUT.u16 NEW_OUTPUT.lds EXPECTED_CRC32\n");return 2;}
 char *end;errno=0;unsigned long expected=strtoul(argv[3],&end,16);
 if(errno||*end||end-argv[3]!=8||expected>UINT32_MAX)return 2;
 FILE *in=fopen(argv[1],"rb");if(!in){perror("input");return 1;}
 int fd=open(argv[2],O_CREAT|O_EXCL|O_WRONLY,0600);if(fd<0){perror("output");fclose(in);return 1;}
 for(unsigned i=0;i<256;i++){uint32_t c=i;for(int j=0;j<8;j++)c=(c>>1)^((c&1)?0xedb88320u:0);table[i]=c;}
 uint8_t data[131072],packed[81920];uint64_t bytes=0;uint32_t crc=~0u;int result=1;
 for(;;){
  size_t n=fread(data,1,sizeof(data),in);if(!n)break;
  if((n&7)||bytes+n>80000000u){fprintf(stderr,"invalid capture length\n");goto done;}
  for(size_t i=0;i<n;i++)crc=table[(crc^data[i])&255]^(crc>>8);
  size_t j=0;
  for(size_t i=0;i<n;i+=8){
   unsigned a=data[i]|((unsigned)data[i+1]<<8),b=data[i+2]|((unsigned)data[i+3]<<8);
   unsigned c=data[i+4]|((unsigned)data[i+5]<<8),d=data[i+6]|((unsigned)data[i+7]<<8);
   if((a|b|c|d)>1023){fprintf(stderr,"invalid sample padding\n");goto done;}
   packed[j++]=a>>2;packed[j++]=((a&3)<<6)|(b>>4);packed[j++]=((b&15)<<4)|(c>>6);
   packed[j++]=((c&63)<<2)|(d>>8);packed[j++]=d&255;
  }
  size_t written=0;while(written<j){ssize_t k=write(fd,packed+written,j-written);if(k<=0){perror("write");goto done;}written+=(size_t)k;}
  bytes+=n;
 }
 if(ferror(in)||bytes!=80000000u||~crc!=(uint32_t)expected){fprintf(stderr,"capture length/checksum failure\n");goto done;}
 if(fsync(fd)){perror("fsync");goto done;}
 result=0;
 done:if(close(fd)){perror("close");result=1;}fclose(in);
 if(!result)printf("{\"status\":\"PACKED_CRC_PASS\",\"samples\":40000000,\"bytes\":50000000,\"crc32\":\"%08x\"}\n",~crc);
 return result;
}
