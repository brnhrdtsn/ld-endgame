/* SPDX-License-Identifier: GPL-2.0-only */
/* The same scheduler is compiled into the driver and the userspace C tests. */
#ifndef ENDGAME_CORE_H
#define ENDGAME_CORE_H
#ifdef __KERNEL__
#include <linux/types.h>
#include <linux/errno.h>
#include <linux/string.h>
typedef u32 eg_u32;
typedef u64 eg_u64;
#else
#include <stdint.h>
#include <errno.h>
#include <string.h>
typedef uint32_t eg_u32;
typedef uint64_t eg_u64;
#endif
#define EG_SLOTS 8
#define EG_BYTES (1024U * 1024U)
enum { EG_ACTIVE=1, EG_PENDING=2, EG_COMPLETE=4, EG_FAULT=8,
       EG_SESSION_DONE=16, EG_CSR_ERROR=32, EG_CAN_START=64 };
enum { EG_FREE, EG_QUEUED, EG_DEVICE, EG_HELD };
struct eg_io {
	void *ctx;
	eg_u32 (*read)(void *, unsigned int);
	void (*write)(void *, unsigned int, eg_u32);
};
struct eg_core {
	struct eg_io io;
	eg_u32 address[EG_SLOTS], token[EG_SLOTS], state[EG_SLOTS];
	unsigned int queue[EG_SLOTS], head, count;
	eg_u32 last_token, held_words, held_error;
	int held, started, done, aborted;
	eg_u64 cancelled;
};
static inline eg_u32 eg_status(struct eg_core *c)
{ return c->io.read(c->io.ctx, 0x18); }
static inline void eg_action(struct eg_core *c, eg_u32 action)
{ c->io.write(c->io.ctx, 0, action); }
static inline void eg_init(struct eg_core *c, struct eg_io io,
			   const eg_u32 addresses[EG_SLOTS])
{
	memset(c, 0, sizeof(*c));
	c->io = io;
	c->held = -1;
	memcpy(c->address, addresses, sizeof(c->address));
}
static inline void eg_pump(struct eg_core *c, eg_u32 status)
{
	unsigned int slot;
	if (!c->count || status & (EG_PENDING | EG_FAULT | EG_CSR_ERROR |
				   EG_SESSION_DONE))
		return;
	slot = c->queue[c->head];
	c->head = (c->head + 1) % EG_SLOTS;
	c->count--;
	c->state[slot] = EG_DEVICE;
	c->io.write(c->io.ctx, 4, c->address[slot]);
	c->io.write(c->io.ctx, 8, EG_BYTES / 8);
	c->io.write(c->io.ctx, 12, c->token[slot]);
	eg_action(c, 4);
}
static inline int eg_submit(struct eg_core *c, unsigned int slot, eg_u32 token)
{
	if (c->aborted || c->done || slot >= EG_SLOTS ||
	    c->state[slot] != EG_FREE || !token || token <= c->last_token)
		return -EINVAL;
	c->last_token = c->token[slot] = token;
	c->state[slot] = EG_QUEUED;
	c->queue[(c->head + c->count++) % EG_SLOTS] = slot;
	if (c->started)
		eg_pump(c, eg_status(c));
	return 0;
}
static inline int eg_start(struct eg_core *c, eg_u64 sid)
{
	eg_u32 status = eg_status(c);
	if (c->started || c->aborted || !c->count ||
	    !(status & EG_CAN_START) || status & (EG_ACTIVE | EG_PENDING |
	    EG_COMPLETE | EG_FAULT | EG_CSR_ERROR | EG_SESSION_DONE))
		return -EBUSY;
	c->io.write(c->io.ctx, 16, (eg_u32)sid);
	c->io.write(c->io.ctx, 20, (eg_u32)(sid >> 32));
	/* From here onward a failed process must retain the DMA pool. */
	c->started = 1;
	eg_pump(c, status);
	eg_action(c, 1);
	return 0;
}
static inline void eg_stop(struct eg_core *c)
{
	if (c->started && !c->done && eg_status(c) & EG_ACTIVE)
		eg_action(c, 2);
}
static inline void eg_abort(struct eg_core *c)
{
	if (!c->done) {
		c->aborted = 1;
		eg_stop(c);
	}
}
/* 1: held completion; 2: drained DONE; 0: try again; negative: fault. */
static inline int eg_event(struct eg_core *c)
{
	eg_u32 status, tag;
	unsigned int i;
	if (c->aborted || !c->started)
		return -EIO;
	if (c->done)
		return 2;
	if (c->held >= 0)
		return 1;
	status = eg_status(c);
	if (status & EG_COMPLETE) {
		tag = c->io.read(c->io.ctx, 28);
		for (i = 0; i < EG_SLOTS; i++)
			if (c->state[i] == EG_DEVICE && c->token[i] == tag)
				break;
		if (i == EG_SLOTS)
			return -EIO;
		c->held_words = c->io.read(c->io.ctx, 32);
		c->held_error = c->io.read(c->io.ctx, 36);
		if (c->held_words > EG_BYTES / 8)
			return -EIO;
		/* A fault without a completion error still forbids data exposure. */
		if (status & (EG_FAULT | EG_CSR_ERROR))
			c->held_error = c->held_error ? c->held_error : 3;
		c->held = i;
		c->state[i] = EG_HELD;
		return 1;
	}
	if (status & (EG_FAULT | EG_CSR_ERROR))
		return -EIO;
	if (status & EG_SESSION_DONE) {
		if (status & EG_ACTIVE)
			return -EIO;
		if (status & EG_PENDING)
			eg_action(c, 16);
		eg_action(c, 64);
		for (i = 0; i < EG_SLOTS; i++) {
			if (c->state[i] != EG_FREE)
				c->cancelled |= (eg_u64)1 << i;
			c->state[i] = EG_FREE;
		}
		c->count = 0;
		c->done = 1;
		return 2;
	}
	eg_pump(c, status);
	return 0;
}
static inline int eg_release(struct eg_core *c, unsigned int slot, eg_u32 token)
{
	if (c->aborted || c->held < 0 || slot != (unsigned int)c->held ||
	    c->token[slot] != token || c->held_error)
		return -EINVAL;
	eg_action(c, 8);
	c->state[slot] = EG_FREE;
	c->held = -1;
	return 0;
}
#endif
