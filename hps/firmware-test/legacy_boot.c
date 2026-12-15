/* Actual patched legacy reset manager + service, modeled register responses. */
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <platform_def.h>
#include <lib/spinlock.h>
#include "socfpga_reset_manager.h"
#include "socfpga_system_manager.h"
#include "endgame_bridge_service.h"
unsigned firmware_errors;
static uint32_t req, ack, rst, control, en;
static bool held;
static unsigned writes;
#define FREQ (RSTMGR_HDSKREQ_FPGAHSREQ | RSTMGR_HDSKREQ_F2SDRAM0REQ)
#define FACK (RSTMGR_HDSKACK_FPGAHSACK | RSTMGR_HDSKACK_F2SDRAM0ACK)
#define FMASK (RSTMGR_BRGMODRST_FPGA2SOC | RSTMGR_BRGMODRST_F2SSDRAM0)
void spin_lock(spinlock_t *p) { (void)p; assert(!held); held=true; }
void spin_unlock(spinlock_t *p) { (void)p; assert(held); held=false; }
uint32_t mmio_read_32(uintptr_t a) {
 assert(held);
 if(a==SOCFPGA_RSTMGR(HDSKREQ)) return req;
 if(a==SOCFPGA_RSTMGR(HDSKACK)) return ack;
 if(a==SOCFPGA_RSTMGR(BRGMODRST)) return rst;
 if(a==SOCFPGA_RSTMGR(HDSKEN)) return en;
 assert(a==SOCFPGA_SYSMGR(FPGA_BRIDGE_CTRL)); return control;
}
void mmio_write_32(uintptr_t a,uint32_t v) {
 assert(held); ++writes;
 if(a==SOCFPGA_RSTMGR(HDSKREQ)) { assert((v&FREQ)==(req&FREQ)); req=v; }
 else if(a==SOCFPGA_RSTMGR(HDSKACK)) { assert((v&FACK)==0);
#ifdef ENDGAME_ACK_TOGGLE
 ack ^= v;
#else
 ack &= ~v;
#endif
 }
 else if(a==SOCFPGA_RSTMGR(BRGMODRST)) { assert((v&FMASK)==(rst&FMASK)); assert((v & ~rst & 3U)==0); rst=v; }
 else { assert(a==SOCFPGA_SYSMGR(FPGA_BRIDGE_CTRL)); control=v; }
}
void mmio_write_64(uintptr_t a,uint64_t v) { (void)a;(void)v;assert(0); }
void udelay(unsigned long us) { (void)us; }
int main(void) {
 for(unsigned bridges=0;bridges<4;++bridges) {
  for(unsigned inherited=0;inherited<2;++inherited) {
   req=inherited?FREQ:0; ack=inherited?FACK:0;
   rst=bridges|FMASK; en=0;control=0;writes=0;
   assert(endgame_bridge_smc(3,3)==0);
   assert((rst&3)==0 && (rst&FMASK)==FMASK);
   assert((ack & (RSTMGR_HDSKACK_SOC2FPGAACK | RSTMGR_HDSKACK_LWSOC2FPGAACK)) == 0);
   assert((req&FREQ)==(inherited?FREQ:0));
   assert((ack&FACK)==(inherited?FACK:0));
   unsigned before=writes;
   assert(endgame_bridge_smc(3,3)==0 && writes==before);
   assert(endgame_bridge_smc(2,3)<0 && writes==before);
   assert(endgame_bridge_smc(3,8)<0 && writes==before);
   for(unsigned m=0;m<256;++m) if(m!=3 && m!=8)
    assert(endgame_bridge_smc(3,m)<0 && writes==before);
   assert(endgame_bridge_smc(3,0x100000003ULL)<0 && writes==before);
   assert(endgame_bridge_smc(0x100000003ULL,3)<0 && writes==before);
  }
 }
 assert(firmware_errors==0);
 puts("PASS: 8 legacy boot states; rejected masks, locked DMA, no F2 control mutation");
}
