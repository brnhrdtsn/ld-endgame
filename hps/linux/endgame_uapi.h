/* SPDX-License-Identifier: GPL-2.0 WITH Linux-syscall-note */
#ifndef ENDGAME_UAPI_H
#define ENDGAME_UAPI_H
#include <linux/types.h>
#include <linux/ioctl.h>

/* Experimental ABI v1. All fields fixed width; no pointers or DMA addresses. */
struct eg_message {
	__u32 kind, slot, token, words, error, reserved;
	__aligned_u64 value;
};
#define EG_INFO    _IOR('E', 0, struct eg_message)
#define EG_SUBMIT  _IOW('E', 1, struct eg_message)
#define EG_START   _IOW('E', 2, struct eg_message)
#define EG_STOP    _IO('E', 3)
#define EG_EVENT   _IOR('E', 4, struct eg_message)
#define EG_RELEASE _IOW('E', 5, struct eg_message)
#define EG_ABORT   _IO('E', 6)
#define EG_COMPLETION 1
#define EG_DONE 2
#endif
