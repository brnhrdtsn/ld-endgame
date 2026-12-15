/* SPDX-License-Identifier: GPL-2.0-only WITH Linux-syscall-note */
#ifndef RF_CAPTURE_UAPI_H
#define RF_CAPTURE_UAPI_H
#include <linux/types.h>
#include <linux/ioctl.h>
struct rf_capture_start { __aligned_u64 session; };
struct rf_capture_status {
 __aligned_u64 session, origin, seen, dropped;
 __u32 flags, snapshot_sequence, submitted, completed, consumed, failed;
};
#define RF_CAPTURE_START _IOW('R',0x60,struct rf_capture_start)
#define RF_CAPTURE_STOP _IO('R',0x61)
#define RF_CAPTURE_STATUS _IOR('R',0x62,struct rf_capture_status)
#endif
