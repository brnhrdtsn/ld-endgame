/* Legacy boot profile. Serialized HPS access; F2SDRAM remains gated. */
#include <lib/spinlock.h>
#include "endgame_bridge_service.h"
#include "endgame_f2sdram.h"

int endgame_boot_bridges_enable(uint32_t mask);
static spinlock_t bridge_lock;

int endgame_bridge_control(bool enable, uint32_t mask)
{
    int result = -1;
    if (mask != 3U && mask != 8U) return -1;
    spin_lock(&bridge_lock);
    if (mask == 3U) {
        /* Never run legacy bridge reset/control after the DMA policy starts. */
        if (enable && endgame_f2sdram_state() == ENDGAME_BRIDGE_BOOT)
            result = endgame_boot_bridges_enable(mask);
    } else if (!enable) {
        result = endgame_f2sdram_disable();
    } else if (endgame_f2sdram_state() != ENDGAME_BRIDGE_BOOT
#ifndef ENDGAME_RF_BOOT
               || endgame_fresh_configuration()
#endif
               ) {
        result = endgame_f2sdram_enable();
    }
    spin_unlock(&bridge_lock);
    return result;
}
int endgame_bridge_smc(uint64_t flags, uint64_t mask)
{
    if ((flags != 2U && flags != 3U) || (mask != 3U && mask != 8U)) return -1;
    return endgame_bridge_control(flags == 3U, (uint32_t)mask);
}
