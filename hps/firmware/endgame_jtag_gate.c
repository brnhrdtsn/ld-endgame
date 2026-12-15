#include "endgame_jtag_gate.h"

bool endgame_jtag_gate_claim(struct endgame_jtag_gate *gate,
                            const struct endgame_probe_io *io)
{
    if (!gate || gate->attempted)
        return false;
    /* Consume before any callback: failure is terminal for this processor boot.
     * Hardware-retained claim additionally rejects a later boot against the
     * same FPGA state. SDM reset provenance rejects CPU-only cold/warm boots.
     * Caller must use this result immediately under the bridge-service lock;
     * it is not a transferable/storable release token. */
    gate->attempted = true;
    return endgame_startup_probe(io) == 0;
}
