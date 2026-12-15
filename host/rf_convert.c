/* Bounded, allocation-free conversion of one LDRF payload. No file/network IO. */
#include <stdint.h>
#include <stddef.h>
#ifdef _WIN32
#define API __declspec(dllexport)
#else
#define API
#endif
typedef struct { uint16_t pending[4]; uint32_t count; } State;

API int rf_convert(const unsigned char *src, size_t bytes, unsigned count,
                   int signed16, State *state, unsigned char *out, size_t capacity) {
    unsigned i, used = 0;
    if (!src || !state || !out || count == 0 || count > 512 ||
        bytes != ((count + 3) / 4) * 8 || state->count > 3 ||
        capacity < 1032) return -1;
    /* Validate the whole frame before advancing conversion state. */
    for (i = 0; i < bytes / 2; ++i) {
        unsigned v = src[2*i] | ((unsigned)src[2*i+1] << 8);
        if ((i < count && v > 1023) || (i >= count && v != 0)) return -1;
    }
    for (i = 0; i < count; ++i) {
        unsigned v = src[2*i] | ((unsigned)src[2*i+1] << 8);
        if (signed16) {
            uint16_t s = (uint16_t)(((int)v - 512) * 64);
            out[used++] = (unsigned char)s;
            out[used++] = (unsigned char)(s >> 8);
        } else {
            state->pending[state->count++] = (uint16_t)v;
            if (state->count == 4) {
                unsigned a=state->pending[0], b=state->pending[1];
                unsigned c=state->pending[2], d=state->pending[3];
                out[used++] = (unsigned char)(a >> 2);
                out[used++] = (unsigned char)((a << 6) | (b >> 4));
                out[used++] = (unsigned char)((b << 4) | (c >> 6));
                out[used++] = (unsigned char)((c << 2) | (d >> 8));
                out[used++] = (unsigned char)d;
                state->count = 0;
            }
        }
    }
    return (int)used;
}
