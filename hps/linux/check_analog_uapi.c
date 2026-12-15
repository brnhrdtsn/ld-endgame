/* SPDX-License-Identifier: GPL-2.0-only */
#include <stddef.h>
#include "analog_dma_uapi.h"
_Static_assert(sizeof(struct analog_dma_start)==24,"start ABI");
_Static_assert(sizeof(struct analog_dma_status)==32,"status ABI");
_Static_assert(offsetof(struct analog_dma_status,session)==24,"session alignment");
_Static_assert(_IOC_SIZE(ANALOG_DMA_START)==24,"ioctl size");
_Static_assert(_IOC_SIZE(ANALOG_DMA_STATUS)==32,"ioctl size");

_Static_assert(_IOC_SIZE(ANALOG_DMA_START_TIMED)==24,"timed start ABI");
_Static_assert(_IOC_SIZE(ANALOG_DMA_FORMAT)==4,"format ABI");

_Static_assert(_IOC_SIZE(AUDIO_DMA_START_EFM)==24,"EFM start ABI");
_Static_assert(AUDIO_DMA_START_EFM!=ANALOG_DMA_START_TIMED,"distinct format command");
