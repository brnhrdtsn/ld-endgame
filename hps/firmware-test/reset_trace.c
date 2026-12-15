/* Host-side characterization of unmodified pinned TF-A reset-manager code.
 * This is a register-response model, not SDM/HPS or memory simulation.
 */
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <platform_def.h>
#include "socfpga_reset_manager.h"
#include "socfpga_f2sdram_manager.h"
#include <lib/mmio.h>

unsigned firmware_errors;
static uint32_t req, en, rst;
static bool stuck_flush, request_seen, flush_seen, reset_seen;
static unsigned long waited;

uint32_t mmio_read_32(uintptr_t addr)
{
    if (addr == SOCFPGA_RSTMGR(HDSKREQ)) return req;
    if (addr == SOCFPGA_RSTMGR(HDSKEN)) return en;
    if (addr == SOCFPGA_RSTMGR(BRGMODRST)) return rst;
    if (addr == SOCFPGA_RSTMGR(HDSKACK)) {
        uint32_t ack = 0;
        if (req & RSTMGR_HDSKREQ_FPGAHSREQ) ack |= RSTMGR_HDSKACK_FPGAHSACK;
        if (stuck_flush || (req & RSTMGR_HDSKREQ_F2SDRAM0REQ))
            ack |= RSTMGR_HDSKACK_F2SDRAM0ACK;
        return ack;
    }
    return 0;
}

void mmio_write_32(uintptr_t addr, uint32_t value)
{
    if (addr == SOCFPGA_RSTMGR(HDSKREQ)) {
        req = value;
        request_seen |= !!(value & RSTMGR_HDSKREQ_FPGAHSREQ);
        flush_seen |= !!(value & RSTMGR_HDSKREQ_F2SDRAM0REQ);
    }
    if (addr == SOCFPGA_RSTMGR(HDSKEN)) en = value;
    if (addr == SOCFPGA_RSTMGR(BRGMODRST)) {
        rst = value;
        reset_seen |= !!(value & RSTMGR_BRGMODRST_F2SSDRAM0);
    }
}
void mmio_write_64(uintptr_t addr, uint64_t value) { (void)addr; (void)value; }
void udelay(unsigned long usec) { waited += usec; }

static void run(bool fail)
{
    req = en = rst = firmware_errors = 0;
    request_seen = flush_seen = reset_seen = false;
    waited = 0;
    stuck_flush = fail;
    int result = socfpga_bridges_disable(F2SDRAM0_MASK);
    printf("disable stuck_flush=%d result=%d errors=%u request=%d flush=%d reset=%d wait_us=%lu\n",
           fail, result, firmware_errors, request_seen, flush_seen, reset_seen, waited);
    /* Characterization assertions: these are observed deficiencies, not a
     * specification for safe DMA teardown. A source fix must change this test.
     */
    assert(!request_seen && !flush_seen && reset_seen);
    assert(result == 0);
    assert(fail ? firmware_errors > 0 : firmware_errors == 0);
}
int main(void)
{
    run(false);
    run(true);
    /* Boot-time enable still pulses FPGA quiescence and flush requests when
     * starting with the hard bridge held in reset. Our FPGA guard treats a
     * sampled request as an epoch-ending event, so boot ordering needs review.
     */
    req = en = firmware_errors = 0;
    rst = RSTMGR_BRGMODRST_F2SSDRAM0;
    stuck_flush = request_seen = flush_seen = reset_seen = false;
    waited = 0;
    int result = socfpga_bridges_enable(F2SDRAM0_MASK);
    printf("enable held_reset result=%d errors=%u request=%d flush=%d reset_final=%u\n",
           result, firmware_errors, request_seen, flush_seen, rst);
    assert(result == 0 && firmware_errors == 0 && request_seen && flush_seen);
    assert(!(rst & RSTMGR_BRGMODRST_F2SSDRAM0));
    puts("PASS: pinned TF-A disable-path characterization (NOT DMA safety qualification)");
    return 0;
}
