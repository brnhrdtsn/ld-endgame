/* Candidate for pinned Agilex 5 TF-A 2ea5afda. No runtime restart path. */
#include <stdint.h>
#include <platform_def.h>
#include <lib/mmio.h>
#include <drivers/delay_timer.h>
#include "socfpga_reset_manager.h"
#ifdef ENDGAME_RF_BOOT
#include "agilex5_system_manager.h"
#endif
#include "endgame_f2sdram.h"

#define FPGA_REQ RSTMGR_HDSKREQ_FPGAHSREQ
#ifdef ENDGAME_RF_BOOT
#define FLUSH_REQ (RSTMGR_HDSKREQ_F2SDRAM0REQ | RSTMGR_HDSKREQ_FPGA2SOCREQ)
#define FLUSH_ACK (RSTMGR_HDSKACK_F2SDRAM0ACK | RSTMGR_HDSKACK_FPGA2SOCACK)
#define BRIDGE_RST (RSTMGR_BRGMODRST_F2SSDRAM0 | RSTMGR_BRGMODRST_FPGA2SOC)
#else
#define FLUSH_REQ RSTMGR_HDSKREQ_F2SDRAM0REQ
#define FLUSH_ACK RSTMGR_HDSKACK_F2SDRAM0ACK
#define BRIDGE_RST RSTMGR_BRGMODRST_F2SSDRAM0
#endif
#define FPGA_ACK RSTMGR_HDSKACK_FPGAHSACK
#define TIMEOUT_US 300000U

static enum endgame_bridge_state state = ENDGAME_BRIDGE_BOOT;

enum endgame_bridge_state endgame_f2sdram_state(void) { return state; }

static int fail(void)
{
    state = ENDGAME_BRIDGE_FAILED;
    return -1;
}

static int wait_ack(uint32_t bit)
{
    for (unsigned int i = 0; i < TIMEOUT_US; ++i) {
        if ((mmio_read_32(SOCFPGA_RSTMGR(HDSKACK)) & bit) == bit)
            return 0;
        udelay(1);
    }
    return -1;
}

static int request(uint32_t bit, uint32_t ack)
{
    mmio_setbits_32(SOCFPGA_RSTMGR(HDSKREQ), bit);
    if ((mmio_read_32(SOCFPGA_RSTMGR(HDSKREQ)) & bit) != bit)
        return -1;
    return wait_ack(ack);
}

int endgame_f2sdram_enable(void)
{
    if (state == ENDGAME_BRIDGE_FAILED || state == ENDGAME_BRIDGE_STOPPED)
        return -1;
    /* Never clear an inherited request: it may describe an unfinished drain. */
    if ((mmio_read_32(SOCFPGA_RSTMGR(HDSKREQ)) & (FPGA_REQ | FLUSH_REQ)) != 0U ||
        (mmio_read_32(SOCFPGA_RSTMGR(HDSKACK)) & (FPGA_ACK | FLUSH_ACK)) != 0U)
        return fail();
    uint32_t reset = mmio_read_32(SOCFPGA_RSTMGR(BRGMODRST));
    if (state == ENDGAME_BRIDGE_LIVE) {
#ifdef ENDGAME_RF_BOOT
        if (!(mmio_read_32(SOCFPGA_SYSMGR(F2S_BRIDGE_CTRL)) & SYSMGR_F2S_BRIDGE_CTRL_EN))
            return fail();
#endif
        return (reset & BRIDGE_RST) != 0U ? fail() : 0;
    }
    if ((reset & BRIDGE_RST) != BRIDGE_RST)
        return fail();
#ifdef ENDGAME_RF_BOOT
    const uint32_t enables = RSTMGR_HDSKEN_FPGAHSEN |
        RSTMGR_HDSKEN_F2SDRAM_FLUSH | RSTMGR_HDSKEN_F2S_FLUSH;
    mmio_setbits_32(SOCFPGA_RSTMGR(HDSKEN), enables);
    if ((mmio_read_32(SOCFPGA_RSTMGR(HDSKEN)) & enables) != enables)
        return fail();
#endif
    /* Requires independently established fresh configuration at integration.
     * No FPGA quiesce pulse is needed for this never-active bridge. */
    mmio_clrbits_32(SOCFPGA_RSTMGR(BRGMODRST), BRIDGE_RST);
    if ((mmio_read_32(SOCFPGA_RSTMGR(BRGMODRST)) & BRIDGE_RST) != 0U)
        return fail();
#ifdef ENDGAME_RF_BOOT
    /* The F2H path has a separate System Manager enable after reset release. */
    if ((mmio_read_32(SOCFPGA_RSTMGR(HDSKACK)) & (FPGA_ACK | FLUSH_ACK)) != 0U)
        return fail();
    mmio_setbits_32(SOCFPGA_SYSMGR(F2S_BRIDGE_CTRL), SYSMGR_F2S_BRIDGE_CTRL_EN);
    if (!(mmio_read_32(SOCFPGA_SYSMGR(F2S_BRIDGE_CTRL)) & SYSMGR_F2S_BRIDGE_CTRL_EN))
        return fail();
#endif
    state = ENDGAME_BRIDGE_LIVE;
    return 0;
}

int endgame_f2sdram_disable(void)
{
    if (state == ENDGAME_BRIDGE_BOOT)
        return fail();
    if (state != ENDGAME_BRIDGE_LIVE)
        return -1;
    if ((mmio_read_32(SOCFPGA_RSTMGR(BRGMODRST)) & BRIDGE_RST) != 0U ||
        (mmio_read_32(SOCFPGA_RSTMGR(HDSKREQ)) & (FPGA_REQ | FLUSH_REQ)) != 0U ||
        (mmio_read_32(SOCFPGA_RSTMGR(HDSKACK)) & (FPGA_ACK | FLUSH_ACK)) != 0U)
        return fail();
    mmio_setbits_32(SOCFPGA_RSTMGR(HDSKEN), RSTMGR_HDSKEN_FPGAHSEN);
    if ((mmio_read_32(SOCFPGA_RSTMGR(HDSKEN)) & RSTMGR_HDSKEN_FPGAHSEN) == 0U)
        return fail();
    if (request(FPGA_REQ, FPGA_ACK) != 0)
        return fail();
    if (request(FLUSH_REQ, FLUSH_ACK) != 0)
        return fail();
    /* Retain both requests and acknowledgements while asserting reset. */
    if ((mmio_read_32(SOCFPGA_RSTMGR(HDSKACK)) & (FPGA_ACK | FLUSH_ACK)) !=
        (FPGA_ACK | FLUSH_ACK))
        return fail();
    mmio_setbits_32(SOCFPGA_RSTMGR(BRGMODRST), BRIDGE_RST);
    udelay(1000);
    if ((mmio_read_32(SOCFPGA_RSTMGR(BRGMODRST)) & BRIDGE_RST) != BRIDGE_RST)
        return fail();
    state = ENDGAME_BRIDGE_STOPPED;
    return 0;
}
