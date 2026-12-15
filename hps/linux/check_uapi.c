/* SPDX-License-Identifier: GPL-2.0-only */
/* Compile-only checks for the Python/native ABI, including on ARM64. */
#include <stddef.h>
#include "endgame_uapi.h"
_Static_assert(sizeof(struct eg_message) == 32, "message size");
_Static_assert(offsetof(struct eg_message, value) == 24, "64-bit field offset");
_Static_assert(_Alignof(struct eg_message) == 8, "message alignment");
_Static_assert(EG_INFO == 0x80204500U, "INFO encoding");
_Static_assert(EG_SUBMIT == 0x40204501U, "SUBMIT encoding");
_Static_assert(EG_START == 0x40204502U, "START encoding");
_Static_assert(EG_STOP == 0x4503U, "STOP encoding");
_Static_assert(EG_EVENT == 0x80204504U, "EVENT encoding");
_Static_assert(EG_RELEASE == 0x40204505U, "RELEASE encoding");
_Static_assert(EG_ABORT == 0x4506U, "ABORT encoding");
