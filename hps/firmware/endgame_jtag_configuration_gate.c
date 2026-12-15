/* Opt-in JTAG-only profile. The default configuration gate stays locked. */
#include <assert.h>
#include <lib/mmio.h>
#include <drivers/delay_timer.h>
#include "endgame_bridge_service.h"
#include "endgame_jtag_gate.h"

static struct endgame_jtag_gate gate;
static uintptr_t address(unsigned a)
{
    static const unsigned offsets[] = {0x14, 0x18, 0x2c, 0x10};
    if (a < 4) return 0x10d11000U + offsets[a];
    if (a == EG_RESET_REASON) return 0x10d1220cU;
    if (a >= EG_ANALOG && a < EG_ANALOG + 22)
        return 0x20021000U + 4U * (a - EG_ANALOG);
    if (a >= EG_REPLAY && a < EG_REPLAY + 16)
        return 0x20020000U + 4U * (a - EG_REPLAY);
    assert(0);
    return 0;
}
static uint32_t read_word(void *context, unsigned a)
{
    (void)context;
    uintptr_t p = address(a);
    return p ? mmio_read_32(p) : 0U;
}
static void write_word(void *context, unsigned a, uint32_t v)
{
    (void)context;
    /* No bridge reset, START, base, replay or system-manager writes. */
    if (!((a == EG_ACK && v == 4) ||
          (a == EG_REQ && (v == 0 || v == 4)) ||
          ((a == EG_ANALOG + 3 || a == EG_ANALOG + 4) && v == UINT32_MAX))) {
        assert(0);
        return;
    }
    uintptr_t p = address(a);
    if (!p)
        return;
    mmio_write_32(p, v);
    (void)mmio_read_32(p);
}
static void delay(void *context, unsigned us)
{
    (void)context;
    udelay(us);
}
__attribute__((noipa)) bool endgame_fresh_configuration(void)
{
    const struct endgame_probe_io io = {0, read_word, write_word, delay, 0};
    return endgame_jtag_gate_claim(&gate, &io);
}
