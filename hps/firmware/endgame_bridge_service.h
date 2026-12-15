#ifndef ENDGAME_BRIDGE_SERVICE_H
#define ENDGAME_BRIDGE_SERVICE_H
#include <stdbool.h>
#include <stdint.h>

int endgame_bridge_control(bool enable, uint32_t mask);
int endgame_bridge_smc(uint64_t flags, uint64_t mask);
/* Board integration must implement this from trusted configuration provenance.
 * The development image links an implementation that always returns false. */
bool endgame_fresh_configuration(void);
#endif
