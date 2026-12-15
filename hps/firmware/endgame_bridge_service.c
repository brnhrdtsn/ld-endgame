/* Serialized, deliberately narrow bridge service for experimental BL31. */
#include <lib/spinlock.h>
#include "endgame_bridge_service.h"
#include "endgame_f2sdram.h"

static spinlock_t bridge_lock;

int endgame_bridge_control(bool enable, uint32_t mask)
{
    int result = -1;
    /* Reject mixed/default masks before any register access. Shared handshake
     * controls must not fall through to the reference bridge implementation. */
    if (mask != (1U << 3))
        return -1;
    spin_lock(&bridge_lock);
    if (!enable) {
        result = endgame_f2sdram_disable();
    } else if (endgame_f2sdram_state() != ENDGAME_BRIDGE_BOOT ||
               endgame_fresh_configuration()) {
        result = endgame_f2sdram_enable();
    }
    spin_unlock(&bridge_lock);
    return result;
}

int endgame_bridge_smc(uint64_t flags, uint64_t mask)
{
    /* Require an explicit mask and reject high bits before narrowing. */
    if ((flags != 2U && flags != 3U) || mask != (1U << 3))
        return -1;
    return endgame_bridge_control(flags == 3U, (uint32_t)mask);
}
