#ifndef TEST_ENDPOINT_ID
#define TEST_ENDPOINT_ID 0x31444e41U
#endif
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <platform_def.h>
#include <lib/spinlock.h>
#include "endgame_bridge_service.h"
#include "endgame_f2sdram.h"
static uint32_t req,ack=4,rst=12,en=4,reason=4U<<29,analog[22],replay[16];
static unsigned writes,releases;
static bool locked;
static const char *mode;
void spin_lock(spinlock_t *p){(void)p;assert(!locked);locked=true;}
void spin_unlock(spinlock_t *p){(void)p;assert(locked);locked=false;}
int endgame_boot_bridges_enable(uint32_t mask){assert(locked&&mask==3);return 0;}
static uint32_t *reg(uintptr_t a){
 if(a==0x10d11014)return &req;if(a==0x10d11018)return &ack;
 if(a==0x10d1102c)return &rst;if(a==0x10d11010)return &en;
 if(a==0x10d1220c)return &reason;
 if(a>=0x20021000&&a<0x20021058)return &analog[(a-0x20021000)/4];
 if(a>=0x20020000&&a<0x20020040)return &replay[(a-0x20020000)/4];
 assert(0);return NULL;
}
uint32_t mmio_read_32(uintptr_t a){assert(locked);return *reg(a);}
void mmio_write_32(uintptr_t a,uint32_t v){
 assert(locked);++writes;
 if(a==0x10d11018){assert((v&~0x804U)==0);ack&=~v;return;}
 if(a==0x10d11014){req=v;if(strcmp(mode,"missing_ack"))ack|=v&0x804U;return;}
 if(a==0x10d11010){assert(v==4);en=v;return;}
 if(a==0x10d1102c){
  assert(((v^rst)&~8U)==0);
  if(!(v&8)){assert(analog[3]==UINT32_MAX&&analog[4]==UINT32_MAX&&req==0&&ack==0);++releases;if(!strcmp(mode,"release_lost"))return;}
  rst=v;return;
 }
 assert((a==0x2002100c||a==0x20021010)&&v==UINT32_MAX);
 *reg(a)=v;
}
void udelay(unsigned long n){(void)n;assert(locked);}
int main(int argc,char **argv){
 assert(argc==2);mode=argv[1];
 analog[0]=TEST_ENDPOINT_ID;analog[1]=4;analog[7]=16384;analog[8]=64;analog[15]=((TEST_ENDPOINT_ID==0x31545345U||TEST_ENDPOINT_ID==0x31545355U)?0x10002:0x10001);
 if(TEST_ENDPOINT_ID==0x31545355U){analog[20]=3;analog[21]=0x10003;}
 replay[0]=0x52465331;replay[1]=0x88;
 if(!strncmp(mode,"reason",6))reason=(uint32_t)atoi(mode+6)<<29;
 if(!strcmp(mode,"used"))analog[3]=1;
 if(!strcmp(mode,"foreign"))req=0x800;
 assert(endgame_bridge_smc(3,UINT64_C(0x100000008))<0&&writes==0);
 assert(endgame_bridge_smc(0,8)<0&&writes==0);
 int rc=endgame_bridge_smc(3,8);
 if(!strcmp(mode,"clean")){
  assert(rc==0&&releases==1&&rst==4&&endgame_f2sdram_state()==ENDGAME_BRIDGE_LIVE);
  unsigned n=writes;assert(endgame_bridge_smc(3,8)==0&&writes==n);
  assert(endgame_bridge_smc(3,3)<0&&writes==n);
  assert(endgame_bridge_smc(2,8)==0&&rst==12);
  n=writes;assert(endgame_bridge_smc(3,8)<0&&writes==n);
 }else{
  assert(rc<0&&rst==12);
  if(strcmp(mode,"release_lost"))assert(releases==0);
  unsigned n=writes;
  /* Repair all visible inputs: the terminal software attempt still rejects. */
  req=ack=0;reason=4U<<29;analog[3]=analog[4]=0;
  assert(endgame_bridge_smc(3,8)<0&&writes==n);
 }
 printf("PASS jtag_service %s releases=%u writes=%u\n",mode,releases,writes);
 return 0;
}
