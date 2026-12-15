/* SPDX-License-Identifier: GPL-2.0-only */
#include <assert.h>
#include <stdio.h>
#include "endgame_core.h"
#include "endgame_uapi.h"

struct model {
	eg_u32 regs[10], status, pending_tag, current_tag, words;
	unsigned int writes[65], ack_count;
	eg_u64 left;
	int current, ending;
};
static eg_u32 rd(void *ctx, unsigned int offset)
{
	struct model *m = ctx;
	return offset == 24 ? m->status : m->regs[offset / 4];
}
static void wr(void *ctx, unsigned int offset, eg_u32 value)
{
	struct model *m = ctx;
	if (offset) { m->regs[offset / 4] = value; return; }
	assert(value <= 64);
	m->writes[value]++;
	switch (value) {
	case 1:
		assert(m->status & EG_CAN_START);
		m->status = (m->status & EG_PENDING) | EG_ACTIVE;
		break;
	case 2:
		assert(m->status & EG_ACTIVE);
		break;
	case 4:
		assert(!(m->status & EG_PENDING));
		assert(!(m->regs[1] & 31) && m->regs[2] == EG_BYTES / 8);
		m->pending_tag = m->regs[3];
		m->status |= EG_PENDING;
		break;
	case 8:
		assert(m->status & EG_COMPLETE);
		m->status &= ~EG_COMPLETE;
		m->current = 0;
		m->ack_count++;
		if (m->ending)
			m->status = (m->status & EG_PENDING) | EG_SESSION_DONE | EG_CAN_START;
		break;
	case 16:
		assert(!(m->status & EG_ACTIVE));
		m->status &= ~EG_PENDING;
		break;
	case 64:
		assert(m->status & EG_SESSION_DONE);
		m->status &= ~EG_SESSION_DONE;
		break;
	default: assert(0);
	}
}
static void tick(struct model *m, int finish)
{
	if (!(m->status & EG_ACTIVE) || m->status & (EG_COMPLETE | EG_FAULT))
		return;
	if (!m->current && m->status & EG_PENDING) {
		m->current = 1;
		m->current_tag = m->pending_tag;
		m->status &= ~EG_PENDING;
	}
	if (m->current && finish) {
		m->words = m->left > EG_BYTES / 8 ? EG_BYTES / 8 : m->left;
		m->left -= m->words;
		m->ending = m->left == 0;
		m->regs[7] = m->current_tag;
		m->regs[8] = m->words;
		m->status |= EG_COMPLETE;
	}
}
static void setup(struct eg_core *c, struct model *m, eg_u64 words)
{
	eg_u32 addresses[EG_SLOTS];
	unsigned int i;
	struct eg_io io = { m, rd, wr };
	memset(m, 0, sizeof(*m));
	m->status = EG_CAN_START;
	m->left = words;
	for (i = 0; i < EG_SLOTS; i++) addresses[i] = 0x100000 + i * EG_BYTES;
	eg_init(c, io, addresses);
}
static void run_session(eg_u64 words)
{
	struct eg_core c;
	struct model m;
	eg_u64 received = 0;
	unsigned int i, tag = EG_SLOTS, iterations = 0;
	int event, held;
	setup(&c, &m, words);
	for (i = 0; i < EG_SLOTS; i++) assert(!eg_submit(&c, i, i+1));
	assert(!m.writes[4]); /* No hardware ownership before START. */
	assert(!eg_start(&c, 0x123456789abcdef0ULL));
	assert(m.regs[4] == 0x9abcdef0 && m.regs[5] == 0x12345678);
	while ((event = eg_event(&c)) != 2) {
		assert(event >= 0 && ++iterations < 100000);
		if (!event) { tick(&m, iterations % 3 == 0); continue; }
		held = c.held;
		assert(eg_event(&c) == 1 && c.held == held);
		assert(eg_submit(&c, held, ++tag) == -EINVAL);
		assert(eg_release(&c, held, c.token[held]+1) == -EINVAL);
		received += c.held_words;
		assert(!eg_release(&c, held, c.token[held]));
		assert(eg_release(&c, held, c.token[held]) == -EINVAL);
		/* Service queues before learning DONE, as a real final full buffer may. */
		assert(!eg_submit(&c, held, ++tag));
	}
	assert(received == words && c.cancelled == 255 && !c.count);
	assert(m.status == EG_CAN_START && m.writes[64] == 1);
	assert(eg_event(&c) == 2 && m.writes[64] == 1);
	eg_abort(&c);
	assert(!c.aborted && !m.writes[2]);
}
int main(void)
{
	struct eg_core c;
	struct model m;
	unsigned int i, cases = 0;
	_Static_assert(sizeof(struct eg_message) == 32, "ABI size");
	_Static_assert(EG_INFO == 0x80204500U, "Python ioctl ABI");
	_Static_assert(EG_EVENT == 0x80204504U, "Python ioctl ABI");
	for (i = 0; i < 33; i++) { run_session((eg_u64)i * EG_BYTES / 8 + i); cases++; }
	setup(&c, &m, 1);
	assert(eg_start(&c, 1) == -EBUSY);
	assert(eg_submit(&c, EG_SLOTS, 1) == -EINVAL);
	assert(eg_submit(&c, 0, 0) == -EINVAL);
	assert(!eg_submit(&c, 0, 0xffffffff));
	assert(eg_submit(&c, 1, 1) == -EINVAL);
	assert(!eg_start(&c, 1));
	assert(eg_start(&c, 1) == -EBUSY);
	cases++;
	/* Outstanding response and process death: STOP but no ACK/CANCEL/reset. */
	tick(&m, 0);
	eg_abort(&c);
	assert(c.aborted && c.state[0] == EG_DEVICE && m.current);
	assert(m.writes[2] == 1 && !m.writes[8] && !m.writes[16]);
	assert(eg_event(&c) == -EIO && eg_submit(&c, 1, 2) == -EINVAL);
	cases++;
	/* Unknown tag and impossible length cannot expose memory. */
	for (i = 0; i < 2; i++) {
		setup(&c, &m, 1); assert(!eg_submit(&c, 0, 1)); assert(!eg_start(&c, 1));
		tick(&m, 1);
		m.regs[i ? 8 : 7] = i ? EG_BYTES / 8 + 1 : 99;
		assert(eg_event(&c) == -EIO && c.held == -1 && !m.writes[8]);
		cases++;
	}
	/* Error completion must remain owned; never ACK or reuse. */
	setup(&c, &m, 1); assert(!eg_submit(&c, 0, 1)); assert(!eg_start(&c, 1));
	tick(&m, 1); m.regs[9] = 2; m.status |= EG_FAULT;
	assert(eg_event(&c) == 1 && c.held_error == 2);
	assert(eg_release(&c, 0, 1) == -EINVAL);
	eg_abort(&c); assert(!m.writes[8]); cases++;
	setup(&c, &m, 1); assert(!eg_submit(&c, 0, 1)); assert(!eg_start(&c, 1));
	m.status |= EG_CSR_ERROR; assert(eg_event(&c) == -EIO); cases++;
	setup(&c, &m, 1); assert(!eg_submit(&c, 0, 1)); assert(!eg_start(&c, 1));
	m.status |= EG_SESSION_DONE; assert(eg_event(&c) == -EIO); cases++;
	/* Before-start failure leaves hardware completely untouched. */
	setup(&c, &m, 1); assert(!eg_submit(&c, 0, 1)); eg_abort(&c);
	assert(!c.started && !m.writes[2] && !m.writes[4]); cases++;
	printf("PASS: %u C scheduler scenarios (shared kernel implementation)\n", cases);
	return 0;
}
