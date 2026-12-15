/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef ENDGAME_ANALOG_CLAIM_H
#define ENDGAME_ANALOG_CLAIM_H
#include <stdint.h>
#include <stdbool.h>
/* Caller serializes all CSR access and holds replay stopped. This proves only
 * unused retained writer state, NOT hard isolation or full configuration. */
struct endgame_analog_csr {
 void *context;
 uint32_t (*read)(void *,unsigned word);
 void (*write)(void *,unsigned word,uint32_t value);
};
/* Explicit CSR contracts; wire formats still need explicit driver opt-in. */
static inline bool endgame_analog_identity_supported(uint32_t identity)
{ return identity==0x31444e41U || identity==0x31545341U || identity==0x31545345U || identity==0x31545355U; }
static inline uint32_t endgame_audio_version(uint32_t identity)
{ return (identity==0x31545345U || identity==0x31545355U)?0x10002U:0x10001U; }
bool endgame_analog_claim_unused(const struct endgame_analog_csr *);
#endif
