/* RFS1 bounded LDS conversion/upload. Caller owns validated exclusive mappings.
 * No mapping, DMA, retry, allocation, or unrestricted physical address access.
 */
#include <stddef.h>
#include <stdint.h>
#if defined(__aarch64__) && !defined(ENDGAME_SCALAR_UNPACK)
#include <arm_neon.h>
#endif

static inline void barrier(void)
{
#if defined(__aarch64__)
    __asm__ volatile("dmb sy" ::: "memory");
#else
    __sync_synchronize(); /* host RAM tests only */
#endif
}

static inline uint64_t unpack4(const uint8_t *p)
{
    uint64_t bits = ((uint64_t)p[0] << 32) | ((uint64_t)p[1] << 24) |
                    ((uint64_t)p[2] << 16) | ((uint64_t)p[3] << 8) | p[4];
    return ((bits >> 30) & 1023) | (((bits >> 20) & 1023) << 16) |
           (((bits >> 10) & 1023) << 32) | ((bits & 1023) << 48);
}

#if defined(__aarch64__) && !defined(ENDGAME_SCALAR_UNPACK)
/* Deinterleave 16 packed groups (80 bytes), then emit 64 uint16 samples.
 * Both table lookups return zero for out-of-range indices. No padding read. */
static inline uint8x16_t gather_byte(uint8x16x4_t table, uint8x16_t tail,
                                    uint8x16_t index)
{
    return vorrq_u8(vqtbl4q_u8(table,index),
                    vqtbl1q_u8(tail,vsubq_u8(index,vdupq_n_u8(64))));
}
static inline void emit8(uint8x8_t a,uint8x8_t b,uint8x8_t c,
                         uint8x8_t d,uint8x8_t e,uint16_t *out)
{
    uint16x8x4_t v;
    v.val[0]=vorrq_u16(vshll_n_u8(a,2),vmovl_u8(vshr_n_u8(b,6)));
    v.val[1]=vorrq_u16(vshll_n_u8(vand_u8(b,vdup_n_u8(63)),4),vmovl_u8(vshr_n_u8(c,4)));
    v.val[2]=vorrq_u16(vshll_n_u8(vand_u8(c,vdup_n_u8(15)),6),vmovl_u8(vshr_n_u8(d,2)));
    v.val[3]=vorrq_u16(vshll_n_u8(vand_u8(d,vdup_n_u8(3)),8),vmovl_u8(e));
    vst4q_u16(out,v);
}
#endif

/* Byte-exact conversion; scalar tail also handles unaligned destinations. */

int rf_stream_unpack(const uint8_t *source, size_t bytes, uint8_t *dest, size_t capacity)
{
    if (!source || !dest || bytes == 0 || bytes % 5 || bytes / 5 > capacity / 8)
        return -1;
    size_t g=0;
#if defined(__aarch64__) && !defined(ENDGAME_SCALAR_UNPACK)
    if (((uintptr_t)dest & 1U)==0) {
        static const uint8_t indices[16]={0,5,10,15,20,25,30,35,40,45,50,55,60,65,70,75};
        const uint8x16_t base=vld1q_u8(indices);
        for (;g+16<=bytes/5;g+=16) {
            const uint8_t *p=source+g*5;
            uint8x16x4_t table={{vld1q_u8(p),vld1q_u8(p+16),vld1q_u8(p+32),vld1q_u8(p+48)}};
            uint8x16_t tail=vld1q_u8(p+64);
            uint8x16_t a=gather_byte(table,tail,base);
            uint8x16_t b=gather_byte(table,tail,vaddq_u8(base,vdupq_n_u8(1)));
            uint8x16_t c=gather_byte(table,tail,vaddq_u8(base,vdupq_n_u8(2)));
            uint8x16_t d=gather_byte(table,tail,vaddq_u8(base,vdupq_n_u8(3)));
            uint8x16_t e=gather_byte(table,tail,vaddq_u8(base,vdupq_n_u8(4)));
            emit8(vget_low_u8(a),vget_low_u8(b),vget_low_u8(c),vget_low_u8(d),vget_low_u8(e),(uint16_t *)(void *)(dest+g*8));
            emit8(vget_high_u8(a),vget_high_u8(b),vget_high_u8(c),vget_high_u8(d),vget_high_u8(e),(uint16_t *)(void *)(dest+g*8+64));
        }
    }
#endif
    for (; g < bytes / 5; ++g) {
        uint64_t codes = unpack4(source + g * 5);
        for (unsigned b = 0; b < 8; ++b) dest[g * 8 + b] = (uint8_t)(codes >> (b * 8));
    }
    return 0;
}

/* Ordered 64-bit Device writes target the two halves of one 128-bit aperture.
 * The hardware accepts the matching byte enables, then crosses clocks in FIFO
 * order. Real ARM/bridge throughput must be measured before deployment claims.
 * Returns -2 on FPGA fault/reset/not-busy; caller aborts the epoch, never retries.
 */
int rf_stream_write_lds(void *csr, void *aperture, const uint8_t *source, size_t bytes)
{
    if (!csr || !aperture || !source || ((uintptr_t)csr & 3) ||
        ((uintptr_t)aperture & 15) || !bytes || bytes % 20 || bytes > 2600000)
        return -1;
    volatile uint32_t *status = (volatile uint32_t *)((uint8_t *)csr + 4);
    volatile uint64_t *port = (volatile uint64_t *)aperture;
    barrier();
    for (size_t g = 0; g < bytes / 5; ++g) {
        if ((g & 511) == 0) {
            barrier();
            uint32_t value = *status;
            if ((value & 7) != 1) return -2;
        }
        port[g & 1] = unpack4(source + g * 5);
    }
    barrier();
    return (*status & 6) ? -2 : 0;
}
