/* SPDX-License-Identifier: GPL-3.0-or-later
 * Serialized DMA ownership contract, NOT a Linux DMA driver.
 * All operations require one external lock; payload ownership extends outside it.
 * A completion is publishable only after DMA visibility/cache synchronization.
 */
#ifndef ENDGAME_EFM_DMA_RING_H
#define ENDGAME_EFM_DMA_RING_H
#include <stdint.h>
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif
#define EFM_RING_SLOTS 64u
#define EFM_RING_BLOCK_BYTES 16384u
#define EFM_RING_BYTES (EFM_RING_SLOTS * EFM_RING_BLOCK_BYTES)
enum efm_ring_state { EFM_RING_OFF, EFM_RING_RUNNING, EFM_RING_FAULT, EFM_RING_STOPPING };
enum efm_slot_state { EFM_SLOT_FREE, EFM_SLOT_DMA, EFM_SLOT_READY, EFM_SLOT_READER, EFM_SLOT_ABORTED };
enum efm_ring_fault { EFM_RING_OK, EFM_RING_FULL, EFM_RING_PROTOCOL, EFM_RING_DMA_ERROR, EFM_RING_COUNTER_LIMIT };
struct efm_ring_token { uint64_t session, ticket; };
struct efm_ring_slot { uint64_t ticket; uint32_t bytes; enum efm_slot_state state; };
struct efm_dma_ring {
    struct efm_ring_slot slots[EFM_RING_SLOTS];
    uint64_t session, issued, published, consumed;
    uint64_t faults, overflows, stale_completions, completed_blocks, released_blocks;
    unsigned depth, inflight, reader_active, high_water;
    enum efm_ring_state state;
    enum efm_ring_fault fault;
    int loss_unknown;
};
/* init only on a fresh, unbound object; depth<=64 supports small-ring tests. */
int efm_ring_init(struct efm_dma_ring *, unsigned depth);
int efm_ring_start(struct efm_dma_ring *); /* OFF only, increments nonwrapping session */
int efm_ring_issue(struct efm_dma_ring *, struct efm_ring_token *, unsigned *slot);
int efm_ring_complete(struct efm_dma_ring *, struct efm_ring_token, size_t bytes, int dma_ok);
int efm_ring_acquire(struct efm_dma_ring *, struct efm_ring_token *, unsigned *slot, size_t *bytes);
/* Returns1 only if data is still publishable; a faulted lease returns0, discarding it. */
int efm_ring_release(struct efm_dma_ring *, struct efm_ring_token);
void efm_ring_stop(struct efm_dma_ring *);
/* Caller proves engine stopped, writes drained, interrupts synchronized. Not a poll.
 * Active readers must separately finish/discard before quiescence is acknowledged. */
int efm_ring_quiesced(struct efm_dma_ring *, int hardware_stopped);
#ifdef __cplusplus
}
#endif
#endif
