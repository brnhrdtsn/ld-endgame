#include <stdbool.h>
#include "endgame_startup_probe.h"
#include "endgame_analog_claim.h"
#define FPGA 4U
#define LIMIT 300000U
static uint32_t r(const struct endgame_probe_io *p,unsigned w){return p->read(p->context,w);}
static void w(const struct endgame_probe_io *p,unsigned a,uint32_t v){p->write(p->context,a,v);}
static uint32_t ar(void *c,unsigned a){return r(c,EG_ANALOG+a);}
static void aw(void *c,unsigned a,uint32_t v){w(c,EG_ANALOG+a,v);}
static void trace(const struct endgame_probe_io *p,const char *label){
 if(p->trace)p->trace(p->context,label,r(p,EG_REQ),r(p,EG_ACK),r(p,EG_RESET));
}
static bool idle(const struct endgame_probe_io *p,uint32_t request,bool claimed,uint32_t identity){
 /* Pinned Agilex5 SDM DDR reset type: 4=JTAG configuration. This is an
  * additional diagnostic prerequisite, not sole proof of hard isolation.
  * Reject POR/nCONFIG/RSU as well: only the tested JTAG profile is admitted. */
 if(((r(p,EG_RESET_REASON)>>29)&7U)!=4U)return false;
 if((r(p,EG_RESET)&15U)!=12U || r(p,EG_REQ)!=request ||
    (r(p,EG_ACK)&~FPGA)!=0 || !(r(p,EG_ENABLE)&FPGA))return false;
 if(!endgame_analog_identity_supported(identity) || r(p,EG_ANALOG)!=identity || r(p,EG_ANALOG+15)!=endgame_audio_version(identity) ||
    (identity==0x31545355U && (r(p,EG_ANALOG+20)!=3U || r(p,EG_ANALOG+21)!=0x10003U)) ||
    r(p,EG_ANALOG+1)!=4 || r(p,EG_ANALOG+7)!=16384 || r(p,EG_ANALOG+8)!=64 ||
    r(p,EG_ANALOG+12)!=0 || r(p,EG_ANALOG+14)!=0)return false;
 for(unsigned i=2;i<=6;i++){
  uint32_t expected=claimed&&(i==3||i==4)?UINT32_MAX:0;
  if(r(p,EG_ANALOG+i)!=expected)return false;
 }
 if(r(p,EG_ANALOG+9)||r(p,EG_ANALOG+10))return false;
 /* Ignore only permitted and credit-ready; warm request may revoke permitted. */
 return r(p,EG_REPLAY)==0x52465331U && !(r(p,EG_REPLAY+1)&~0x88U) &&
        !r(p,EG_REPLAY+2) && !r(p,EG_REPLAY+3) &&
        !r(p,EG_REPLAY+10) && !r(p,EG_REPLAY+11);
}
static bool wait_ack(const struct endgame_probe_io *p,uint32_t req,uint32_t ack,uint32_t identity){
 for(unsigned n=0;n<LIMIT;n++){
  if(!idle(p,req,true,identity))return false;
  if(r(p,EG_ACK)==ack)return true;
  p->delay_us(p->context,1);
 }
 return false;
}
int endgame_startup_probe(const struct endgame_probe_io *p){
 if(!p||!p->read||!p->write||!p->delay_us)return -1;
 uint32_t identity=r(p,EG_ANALOG);
 trace(p,"before");
 if(!idle(p,0,false,identity))return -2;
 struct endgame_analog_csr csr={(void *)p,ar,aw};
 if(!endgame_analog_claim_unused(&csr))return -3;
 if(!idle(p,0,true,identity))return -4;
 /* Consume the retained marker BEFORE touching the initial acknowledgement.
  * This only characterizes an unused writer; it is NOT configuration proof. */
 if(r(p,EG_ACK)&FPGA)w(p,EG_ACK,FPGA);
 if(!wait_ack(p,0,0,identity))return -5;
 for(unsigned n=0;n<1000;n++){
  if(!idle(p,0,true,identity)||r(p,EG_ACK)!=0)return -13;
  p->delay_us(p->context,1);
 }
 trace(p,"initial_ack_cleared");
 if(!idle(p,0,true,identity))return -6;
 w(p,EG_REQ,FPGA);
 if(!wait_ack(p,FPGA,FPGA,identity))return -7;
 trace(p,"new_request_acknowledged");
 /* Only the request issued above may be cleared here. No inherited request. */
 if(!idle(p,FPGA,true,identity))return -8;
 w(p,EG_REQ,0);
 if(r(p,EG_REQ)!=0)return -9;
 /* Allow request/ACK synchronizers to retire before clearing the sticky bit. */
 p->delay_us(p->context,100);
 if(!idle(p,0,true,identity))return -10;
 if(r(p,EG_ACK)&FPGA)w(p,EG_ACK,FPGA);
 if(!wait_ack(p,0,0,identity))return -11;
 for(unsigned n=0;n<1000;n++){
  if(!idle(p,0,true,identity)||r(p,EG_ACK)!=0)return -12;
  p->delay_us(p->context,1);
 }
 trace(p,"complete_bridge_still_held");
 return 0;
}
