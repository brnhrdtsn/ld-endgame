#pragma once
#include <stdint.h>
uint32_t mmio_read_32(uintptr_t addr);
void mmio_write_32(uintptr_t addr, uint32_t value);
void mmio_write_64(uintptr_t addr, uint64_t value);
static inline void mmio_setbits_32(uintptr_t a, uint32_t bits)
{ mmio_write_32(a, mmio_read_32(a) | bits); }
static inline void mmio_clrbits_32(uintptr_t a, uint32_t bits)
{ mmio_write_32(a, mmio_read_32(a) & ~bits); }
static inline void mmio_clrsetbits_32(uintptr_t a, uint32_t clear, uint32_t set)
{ mmio_write_32(a, (mmio_read_32(a) & ~clear) | set); }
