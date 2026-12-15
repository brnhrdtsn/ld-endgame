/* Aligned 32-bit Device-memory accesses. Mapping/lifetime belong to caller. */
#include <stdint.h>
#include <stddef.h>

static inline void barrier(void)
{
#if defined(__aarch64__)
    __asm__ volatile("dmb sy" ::: "memory");
#else
    /* Native host-memory test only; deployed backend requires aarch64. */
    __sync_synchronize();
#endif
}

uint32_t rf_read32(void *base, uint32_t offset)
{
    barrier();
    uint32_t value = *(volatile uint32_t *)((uint8_t *)base + offset);
    barrier();
    return value;
}

void rf_write32(void *base, uint32_t offset, uint32_t value)
{
    barrier();
    *(volatile uint32_t *)((uint8_t *)base + offset) = value;
    barrier();
}
