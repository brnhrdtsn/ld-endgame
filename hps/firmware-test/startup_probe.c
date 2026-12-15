#ifndef TEST_ENDPOINT_ID
#define TEST_ENDPOINT_ID 0x31444e41U
#endif
#include <assert.h>
#include <stdio.h>
#include <string.h>
#include "endgame_startup_probe.h"
#include "endgame_jtag_gate.h"
struct model {uint32_t v[160];unsigned writes,requests,clears,delays;const char *test;};
static int is(struct model *m,const char *s){return !strcmp(m->test,s);}
static uint32_t rd(void *c,unsigned a){struct model *m=c;assert(a<160);return m->v[a];}
static void wr(void *c,unsigned a,uint32_t v){
 struct model *m=c;++m->writes;
 assert((m->v[EG_RESET]&15)==12 || is(m,"bridge_changed"));
 if(a==EG_ANALOG+3||a==EG_ANALOG+4){assert(v==UINT32_MAX);if(!is(m,"claim_write_lost"))m->v[a]=v;return;}
 assert(m->v[EG_ANALOG+3]==UINT32_MAX&&m->v[EG_ANALOG+4]==UINT32_MAX);
 if(a==EG_ACK){assert(v==4);++m->clears;if(!is(m,"initial_ack_stuck")&&!(is(m,"release_ack_stuck")&&m->requests))m->v[a]&=~v;return;}
 assert(a==EG_REQ&&(v==0||v==4));
 if(is(m,"request_write_lost"))return;
 m->v[a]=v;
 if(v){++m->requests;if(!is(m,"missing_ack"))m->v[EG_ACK]=4;
  if(is(m,"identity_changed"))m->v[EG_ANALOG]=m->v[EG_ANALOG]==0x31444e41U?0x31545341U:0x31444e41U;
  if(is(m,"reason_changed"))m->v[EG_RESET_REASON]=1U<<29;
  if(is(m,"bridge_changed"))m->v[EG_RESET]=4;
  if(is(m,"replay_changed"))m->v[EG_REPLAY+1]|=32;
 }
}
static void delay(void *c,unsigned n){struct model *m=c;m->delays+=n;if((is(m,"initial_ack_reappears")&&m->clears==1)||(is(m,"ack_reappears")&&m->clears==2))m->v[EG_ACK]=4;}
int main(void){
 const char *cases[]={"clean","no_initial_ack","request_inherited","foreign_ack","bridge_released","disabled_handshake","writer_used","replay_used","wrong_identity","claim_write_lost","initial_ack_stuck","request_write_lost","missing_ack","bridge_changed","replay_changed","release_ack_stuck","ack_reappears","initial_ack_reappears","por","warm","cold","nconfig","rsu","reserved6","reserved7","reason_changed","identity_changed","wrong_version"};
 for(unsigned i=0;i<sizeof(cases)/sizeof(*cases);i++){
  struct model m={0};m.test=cases[i];m.v[EG_RESET_REASON]=4U<<29;m.v[EG_RESET]=12;m.v[EG_ACK]=4;m.v[EG_ENABLE]=4;
  m.v[EG_ANALOG]=TEST_ENDPOINT_ID;m.v[EG_ANALOG+1]=4;m.v[EG_ANALOG+7]=16384;m.v[EG_ANALOG+8]=64;m.v[EG_ANALOG+15]=((TEST_ENDPOINT_ID==0x31545345U||TEST_ENDPOINT_ID==0x31545355U)?0x10002:0x10001);
  if(TEST_ENDPOINT_ID==0x31545355U){m.v[EG_ANALOG+20]=3;m.v[EG_ANALOG+21]=0x10003;}
  m.v[EG_REPLAY]=0x52465331;m.v[EG_REPLAY+1]=0x88;
  if(i>=18&&i<=24){const unsigned reasons[]={0,1,2,3,5,6,7};m.v[EG_RESET_REASON]=reasons[i-18]<<29;}
  if(is(&m,"no_initial_ack"))m.v[EG_ACK]=0;
  if(is(&m,"request_inherited"))m.v[EG_REQ]=4;
  if(is(&m,"foreign_ack"))m.v[EG_ACK]|=0x800;
  if(is(&m,"bridge_released"))m.v[EG_RESET]=4;
  if(is(&m,"disabled_handshake"))m.v[EG_ENABLE]=0;
  if(is(&m,"writer_used"))m.v[EG_ANALOG+9]=1;
  if(is(&m,"replay_used"))m.v[EG_REPLAY+1]|=32;
  if(is(&m,"wrong_version"))m.v[EG_ANALOG+15]=(TEST_ENDPOINT_ID==0x31545345U||TEST_ENDPOINT_ID==0x31545355U)?0x10001:0x10002;
  if(is(&m,"wrong_identity"))m.v[EG_ANALOG]=0;
  struct endgame_probe_io p={&m,rd,wr,delay,NULL};
  struct endgame_jtag_gate gate={0};
  struct model copy=m;struct endgame_probe_io gate_io={&copy,rd,wr,delay,NULL};
  bool granted=endgame_jtag_gate_claim(&gate,&gate_io);
  assert(granted==(i<2));assert(gate.attempted);
  unsigned gate_writes=copy.writes;
  assert(!endgame_jtag_gate_claim(&gate,&gate_io)&&copy.writes==gate_writes);
  /* Even reconstructing volatile state cannot reuse the consumed FPGA claim. */
  if(i<2){struct endgame_jtag_gate boot={0};assert(!endgame_jtag_gate_claim(&boot,&gate_io)&&copy.writes==gate_writes);}
  int rc=endgame_startup_probe(&p);
  if(i<2){assert(rc==0&&m.v[EG_REQ]==0&&m.v[EG_ACK]==0&&m.v[EG_RESET]==12);unsigned n=m.writes;assert(endgame_startup_probe(&p)<0&&n==m.writes);}
  else assert(rc<0);
  if(is(&m,"wrong_version"))assert(m.writes==0);
  if((i>=2&&i<=8)||(i>=18&&i<=24))assert(m.writes==0);
  if(is(&m,"claim_write_lost")||is(&m,"initial_ack_stuck"))assert(!m.requests);
  if(is(&m,"reason_changed")||is(&m,"missing_ack")||is(&m,"bridge_changed")||is(&m,"replay_changed"))assert(m.v[EG_REQ]==4);
  printf("PASS startup_probe %s rc=%d writes=%u\n",m.test,rc,m.writes);
 }
 struct endgame_jtag_gate invalid={0};
 assert(!endgame_jtag_gate_claim(NULL,NULL));
 assert(!endgame_jtag_gate_claim(&invalid,NULL)&&invalid.attempted);
 assert(!endgame_jtag_gate_claim(&invalid,NULL));
 return 0;
}
