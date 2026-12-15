/* Decode complete little-endian LDRF records from a bounded DMA block.
 * The caller carries an incomplete record into the next block. The conversion
 * state is discarded on any error; no partial block is sent. */
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#if defined(__AARCH64EL__) && defined(__ARM_NEON)
#include <arm_neon.h>
#endif
#if defined(__ARM_FEATURE_CRC32)
#include <arm_acle.h>
#else
#include <zlib.h>
#endif

struct rf_pack_state {
    uint64_t session, sequence, samples, group;
    uint32_t in_group, ended, tail_size;
    unsigned char tail[1080];
};

static uint64_t load64(const unsigned char *p)
{
    uint64_t value;
    memcpy(&value, p, sizeof(value));
    return value;
}

static uint32_t checksum(const unsigned char *p, size_t n)
{
#if defined(__ARM_FEATURE_CRC32)
    uint32_t crc = UINT32_MAX;
    while (n >= 8) {
        crc = __crc32d(crc, load64(p));
        p += 8;
        n -= 8;
    }
    while (n--) crc = __crc32b(crc, *p++);
    return ~crc;
#else
    return (uint32_t)crc32(0, p, n);
#endif
}

static void emit(unsigned char *p, uint64_t group)
{
    p[0] = group >> 32;
    p[1] = group >> 24;
    p[2] = group >> 16;
    p[3] = group >> 8;
    p[4] = group;
}

#if defined(__AARCH64EL__) && defined(__ARM_NEON)
/* Eight groups of four U10 samples. Compute the five packed bytes for each
 * group in parallel, then interleave the five rows into wire order. */
static int pack_groups(const unsigned char *codes, size_t groups, unsigned char *out)
{
    static const uint8_t interleave[48] = {
        0,8,16,24,32, 1,9,17,25,33, 2,10,18,26,34, 3,
        11,19,27,35, 4,12,20,28,36, 5,13,21,29,37, 6,14,
        22,30,38, 7,15,23,31,39, 0,0,0,0,0,0,0,0
    };
    uint16x8_t used_bits = vdupq_n_u16(0);
    for (size_t i = 0; i < groups; ++i, codes += 64, out += 40) {
        uint16x8x4_t samples = vld4q_u16((const uint16_t *)codes);
        uint16x8_t a = samples.val[0], b = samples.val[1];
        uint16x8_t c = samples.val[2], d = samples.val[3];
        used_bits = vorrq_u16(used_bits, vorrq_u16(vorrq_u16(a, b), vorrq_u16(c, d)));
        uint8x8_t byte1 = vmovn_u16(vorrq_u16(vshlq_n_u16(a, 6), vshrq_n_u16(b, 4)));
        uint8x8_t byte2 = vmovn_u16(vorrq_u16(vshlq_n_u16(b, 4), vshrq_n_u16(c, 6)));
        uint8x8_t byte3 = vmovn_u16(vorrq_u16(vshlq_n_u16(c, 2), vshrq_n_u16(d, 8)));
        uint8x16x3_t rows;
        rows.val[0] = vcombine_u8(vshrn_n_u16(a, 2), byte1);
        rows.val[1] = vcombine_u8(byte2, byte3);
        rows.val[2] = vcombine_u8(vmovn_u16(d), vdup_n_u8(0));
        vst1q_u8(out, vqtbl3q_u8(rows, vld1q_u8(interleave)));
        vst1q_u8(out + 16, vqtbl3q_u8(rows, vld1q_u8(interleave + 16)));
        vst1_u8(out + 32, vget_low_u8(vqtbl3q_u8(rows, vld1q_u8(interleave + 32))));
    }
    return vmaxvq_u16(used_bits) <= 1023;
}
#endif

static int rf_pack_block(struct rf_pack_state *s, const unsigned char *p, size_t size,
                  unsigned char *out, size_t capacity, size_t *used, size_t *written)
{
    *used = *written = 0;
    while (size) {
        if (s->ended) return -1;
        if (size < 48) break;
        uint64_t tag = load64(p), count = load64(p + 32);
        unsigned kind = tag & 0xffffu;
        if ((tag >> 16) != UINT64_C(0x4c4452460001) || (kind != 1 && kind != 2) ||
            load64(p + 8) != s->session || load64(p + 16) != s->sequence ||
            load64(p + 24) != s->samples || load64(p + 40) ||
            (kind == 1 && (!count || count > 512)) || (kind == 2 && count))
            return -2;
        size_t padded = (count + 3) & ~(size_t)3;
        size_t bytes = 56 + padded * 2;
        if (size < bytes) break;
        if (load64(p + bytes - 8) != checksum(p, bytes - 8)) return -3;
        if (capacity - *written < (count + s->in_group) / 4 * 5) return -4;
        if (s->samples > UINT64_MAX - count || s->sequence == UINT64_MAX) return -5;
        size_t i = 0;
        const unsigned char *codes = p + 48;
        if (!s->in_group) {
#if defined(__AARCH64EL__) && defined(__ARM_NEON)
            if (count >= 32 && (uintptr_t)codes % sizeof(uint16_t) == 0) {
                size_t groups = count / 32;
                if (!pack_groups(codes, groups, out + *written)) return -6;
                i = groups * 32;
                *written += groups * 40;
            }
#endif
            for (; i + 4 <= count; i += 4) {
                uint64_t lanes = load64(codes + 2*i);
                if (lanes & UINT64_C(0xfc00fc00fc00fc00)) return -6;
                uint64_t group = ((lanes & 1023) << 30) | (((lanes >> 16) & 1023) << 20)
                               | (((lanes >> 32) & 1023) << 10) | (lanes >> 48);
                emit(out + *written, group);
                *written += 5;
            }
        }
        for (; i < padded; ++i) {
            unsigned v = codes[2*i] | ((unsigned)codes[2*i + 1] << 8);
            if (v > 1023 || (i >= count && v)) return -6;
            if (i >= count) continue;
            s->group = (s->group << 10) | v;
            if (++s->in_group == 4) {
                emit(out + *written, s->group);
                *written += 5;
                s->group = 0;
                s->in_group = 0;
            }
        }
        if (kind == 2) {
            if (s->in_group) return -7;
            s->ended = 1;
        }
        s->samples += count;
        ++s->sequence;
        *used += bytes;
        p += bytes;
        size -= bytes;
    }
    return 0;
}

uint32_t rf_crc32(const unsigned char *p, size_t size)
{
    return checksum(p, size);
}

int rf_pack_slot(struct rf_pack_state *s, const unsigned char *p, size_t size,
                 unsigned char *out, size_t capacity, size_t *written)
{
    size_t used, bytes;
    *written = 0;
    if (s->tail_size) {
        size_t extra = sizeof(s->tail) - s->tail_size;
        if (extra > size) extra = size;
        memcpy(s->tail + s->tail_size, p, extra);
        int rc = rf_pack_block(s, s->tail, s->tail_size + extra, out, capacity, &used, &bytes);
        if (rc) return rc;
        if (!used) {
            s->tail_size += extra;
            return s->tail_size < sizeof(s->tail) ? 0 : -8;
        }
        if (used < s->tail_size) return -8;
        size_t advance = used - s->tail_size;
        p += advance;
        size -= advance;
        out += bytes;
        capacity -= bytes;
        *written = bytes;
        s->tail_size = 0;
    }
    int rc = rf_pack_block(s, p, size, out, capacity, &used, &bytes);
    if (rc) return rc;
    s->tail_size = size - used;
    if (s->tail_size >= sizeof(s->tail)) return -8;
    memcpy(s->tail, p + used, s->tail_size);
    *written += bytes;
    return 0;
}
