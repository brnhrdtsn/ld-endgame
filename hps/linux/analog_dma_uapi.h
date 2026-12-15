/* SPDX-License-Identifier: GPL-2.0-only WITH Linux-syscall-note */
#ifndef ANALOG_DMA_UAPI_H
#define ANALOG_DMA_UAPI_H
#include <linux/types.h>
#include <linux/ioctl.h>
struct analog_dma_start { __aligned_u64 session, epoch, rf_origin; };
struct analog_dma_status { __u32 status, frontend, source, produced, consumed, reserved; __aligned_u64 session; };
#define ANALOG_DMA_START _IOW('A',0x40,struct analog_dma_start)
#define ANALOG_DMA_READY _IO('A',0x41)
#define ANALOG_DMA_STOP _IO('A',0x42)
#define ANALOG_DMA_STATUS _IOR('A',0x43,struct analog_dma_status)
/* Explicit opt-in: the old START cannot arm an ASH1 endpoint. */
#define ANALOG_DMA_START_TIMED _IOW('A',0x44,struct analog_dma_start)
#define ANALOG_DMA_FORMAT _IOR('A',0x45,__u32)
/* Same ring and start structure; explicitly rejects non-ESH1 images. */
#define AUDIO_DMA_START_EFM _IOW('A',0x46,struct analog_dma_start)
#endif
