/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef TEST_ENDPOINT_ID
#define TEST_ENDPOINT_ID 0x31444e41U
#endif
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "endgame_analog_claim.h"
struct fake {uint32_t r[22];unsigned writes,fail_write,fault_after,switch_identity;};
static uint32_t rd(void *p,unsigned w){return ((struct fake*)p)->r[w];}
static void wr(void *p,unsigned w,uint32_t v){
 struct fake *f=p;assert(w==3 || w==4);f->writes++;
 if(f->writes!=f->fail_write)f->r[w]=v;
 if(f->writes==f->switch_identity)f->r[0]=f->r[0]==0x31444e41U?0x31545341U:0x31444e41U;
 if(f->writes==f->fault_after)f->r[1]|=8;
}
static void init(struct fake *f){memset(f,0,sizeof(*f));f->r[0]=TEST_ENDPOINT_ID;f->r[15]=((TEST_ENDPOINT_ID==0x31545345U||TEST_ENDPOINT_ID==0x31545355U)?0x10002:0x10001);if(TEST_ENDPOINT_ID==0x31545355U){f->r[20]=3;f->r[21]=0x10003;}f->r[7]=16384;f->r[8]=64;f->r[1]=4;}
int main(void){
 struct fake f;struct endgame_analog_csr io={&f,rd,wr};unsigned cases=0;
 assert(!endgame_analog_claim_unused(0));
 init(&f);assert(endgame_analog_claim_unused(&io));assert(f.writes==2);
 assert(!endgame_analog_claim_unused(&io));assert(f.writes==2);cases++;
 init(&f);f.r[15]=(TEST_ENDPOINT_ID==0x31545345U||TEST_ENDPOINT_ID==0x31545355U)?0x10001:0x10002;
 assert(!endgame_analog_claim_unused(&io)&&!f.writes);cases++;
 if(TEST_ENDPOINT_ID==0x31545355U){
  for(unsigned w=20;w<=21;w++){init(&f);f.r[w]^=1;assert(!endgame_analog_claim_unused(&io)&&!f.writes);cases++;}
 }
 unsigned words[]={0,15,7,8,1,12,14,9,10,5,6,3,4};
 for(unsigned i=0;i<sizeof(words)/sizeof(words[0]);i++){
  init(&f);f.r[words[i]]^=1;assert(!endgame_analog_claim_unused(&io));assert(!f.writes);cases++;
 }
 for(unsigned i=1;i<=2;i++){
  init(&f);f.fail_write=i;assert(!endgame_analog_claim_unused(&io));assert(f.writes==i);
  if(i==2){f.fail_write=0;assert(!endgame_analog_claim_unused(&io));}cases++;
  init(&f);f.fault_after=i;assert(!endgame_analog_claim_unused(&io));assert(f.writes==i);cases++;
 }
 /* A reboot recreating C state cannot erase a consumed hardware claim. */
 init(&f);assert(endgame_analog_claim_unused(&io));
 struct endgame_analog_csr after_boot={&f,rd,wr};assert(!endgame_analog_claim_unused(&after_boot));cases++;
 /* An ordinary session may replace the staging marker; accepted/staged
  * nonzero state still rejects another startup claim. */
 init(&f);f.r[3]=f.r[9]=1;assert(!endgame_analog_claim_unused(&io));cases++;
 for(unsigned n=1;n<=2;n++){init(&f);f.switch_identity=n;assert(!endgame_analog_claim_unused(&io));cases++;}
 printf("PASS analog retained claim: %u cases; no START or bridge writes\n",cases);
}
