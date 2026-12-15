/* Dedicated trial profile. Called once by BL31 before entering nonsecure code. */
#include <platform_def.h>
#include <lib/mmio.h>
#include "socfpga_reset_manager.h"
#include "endgame_bridge_service.h"
#include "endgame_f2sdram.h"

static bool recorder_unused(void)
{
    const uintptr_t csr = 0x20023000U;
    return mmio_read_32(csr + 0x40) == 0x31454352U &&
           mmio_read_32(csr + 0x44) == 0x00010000U &&
           mmio_read_32(csr + 0x28) == 0 &&
           mmio_read_32(csr + 0x18) == 0x40 &&
           mmio_read_32(csr + 0x7c) == 8;
}

int endgame_rf_cold_boot(void)
{
    /* No reset assertion here: a partially live or inherited epoch stays closed. */
    if ((mmio_read_32(0x10d1220cU) >> 29) != 4 ||
        (mmio_read_32(SOCFPGA_RSTMGR(BRGMODRST)) & 15U) != 15U ||
        endgame_f2sdram_state() != ENDGAME_BRIDGE_BOOT)
        return -1;
    if (endgame_bridge_control(true, 3) != 0)
        return -2;
    /* The shared gate obtains both FPGA ACKs and releases its own request.
     * The RF guard stays quarantined across this challenge after any use.
     * No other CPU is running nonsecure software in this startup phase. */
    if (!endgame_fresh_configuration() || !recorder_unused())
        return -3;
    return endgame_f2sdram_enable();
}
