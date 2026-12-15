#ifndef ENDGAME_JTAG_GATE_H
#define ENDGAME_JTAG_GATE_H
#include <stdbool.h>
#include "endgame_startup_probe.h"
/* Candidate only: caller holds bridge-service lock, exclusively owns all CSR
 * access, and has independently qualified isolation/full JTAG configuration.
 * No production firmware selects this until that profile is qualified.
 * Zero-initialize once at BL31 boot, NEVER on a stream restart. */
struct endgame_jtag_gate { bool attempted; };
bool endgame_jtag_gate_claim(struct endgame_jtag_gate *,
                            const struct endgame_probe_io *);
#endif
