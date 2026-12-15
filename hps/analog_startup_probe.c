/* Explicit unused-writer diagnostic; no bridge release/START/DMA writes. */
#define _POSIX_C_SOURCE 200809L
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/file.h>
#include <time.h>
#include "firmware/endgame_startup_probe.h"
struct maps {volatile uint32_t *reset,*analog,*replay,*system;};
static void barrier(void){__asm__ volatile("dsb sy" ::: "memory");}
static volatile uint32_t *address(struct maps *m,unsigned a){
 static const unsigned offsets[]={0x14,0x18,0x2c,0x10};
 if(a==EG_RESET_REASON)return m->system+0x20c/4;
 if(a<4)return m->reset+offsets[a]/4;
 if(a>=EG_ANALOG&&a<EG_ANALOG+22)return m->analog+a-EG_ANALOG;
 if(a>=EG_REPLAY&&a<EG_REPLAY+16)return m->replay+a-EG_REPLAY;
 abort();
}
static uint32_t rd(void *c,unsigned a){barrier();uint32_t v=*address(c,a);barrier();return v;}
static void wr(void *c,unsigned a,uint32_t v){
 if(!((a==EG_ACK&&v==4)||(a==EG_REQ&&(v==0||v==4))||
      ((a==EG_ANALOG+3||a==EG_ANALOG+4)&&v==UINT32_MAX)))abort();
 barrier();*address(c,a)=v;barrier();(void)rd(c,a);
}
static void delay(void *c,unsigned us){(void)c;struct timespec t={0,(long)us*1000};while(nanosleep(&t,&t));}
static void trace(void *c,const char *s,uint32_t req,uint32_t ack,uint32_t reset){
 (void)c;printf("%s req=%08x ack=%08x reset=%08x\n",s,req,ack,reset);fflush(stdout);
}
int main(int argc,char **argv){
 if(argc!=2||strcmp(argv[1],"--qualify-unused-writer")){fprintf(stderr,"Explicit --qualify-unused-writer required\n");return 2;}
 int lock=open("/run/endgame-startup-probe.lock",O_CREAT|O_RDWR,0600);
 if(lock<0||flock(lock,LOCK_EX|LOCK_NB)){perror("exclusive lock");return 2;}
 int fd=open("/dev/mem",O_RDWR|O_SYNC);if(fd<0){perror("/dev/mem");return 2;}
 struct maps m;
 m.system=mmap(NULL,4096,PROT_READ,MAP_SHARED,fd,0x10d12000);
 m.reset=mmap(NULL,4096,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0x10d11000);
 m.analog=mmap(NULL,4096,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0x20021000);
 m.replay=mmap(NULL,4096,PROT_READ,MAP_SHARED,fd,0x20020000);
 if(m.system==MAP_FAILED||m.reset==MAP_FAILED||m.analog==MAP_FAILED||m.replay==MAP_FAILED){perror("mmap");return 2;}
 printf("SDM_COLD3=%08x RESET_TYPE=%u\n",rd(&m,EG_RESET_REASON),(rd(&m,EG_RESET_REASON)>>29)&7U);
 struct endgame_probe_io io={&m,rd,wr,delay,trace};int rc=endgame_startup_probe(&io);
 printf("PROBE_RESULT=%d BRIDGE_NOT_RELEASED CLAIM=%08x:%08x\n",rc,rd(&m,EG_ANALOG+4),rd(&m,EG_ANALOG+3));
 munmap((void *)m.system,4096);munmap((void *)m.reset,4096);munmap((void *)m.analog,4096);munmap((void *)m.replay,4096);close(fd);close(lock);return rc?1:0;
}
