#ifndef ENDGAME_STARTUP_PROBE_H
#define ENDGAME_STARTUP_PROBE_H
#include <stdint.h>
enum { EG_REQ=0, EG_ACK=1, EG_RESET=2, EG_ENABLE=3, EG_RESET_REASON=4, EG_ANALOG=64, EG_REPLAY=128 };
struct endgame_probe_io {
 void *context;
 uint32_t (*read)(void *,unsigned);
 void (*write)(void *,unsigned,uint32_t);
 void (*delay_us)(void *,unsigned);
 void (*trace)(void *,const char *,uint32_t,uint32_t,uint32_t);
};
/* Diagnostic only. Never releases bridge, writes START, or grants a permit.
 * Exclusive caller; no DMA driver/replay/firmware bridge operations concurrent.
 * Failure leaves any owned request asserted, and the retained claim consumed. */
int endgame_startup_probe(const struct endgame_probe_io *);
#endif
