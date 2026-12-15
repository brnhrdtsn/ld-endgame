/* Emit ethadc v1 U10P datagrams from continuous, packed 40 MS/s LDS data.
 * Build on Linux with cc -O2 -shared -fPIC ethadc_packets.c -o ethadc_packets.so.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <stdint.h>
#include <string.h>
#include <netinet/in.h>
#include <linux/udp.h>
#include <sys/socket.h>

enum { BATCH = 32, PAYLOAD = 1440, HEADER = 16 };

static void put16(uint8_t *p, unsigned value)
{
    p[0] = value;
    p[1] = value >> 8;
}

static void put32(uint8_t *p, uint32_t value)
{
    put16(p, value);
    put16(p + 2, value >> 16);
}

/* The caller retains the final packet until it knows whether END is valid.
 * Sequence is the absolute packet index so wrapping u32 cannot issue RESTART.
 * A send failure terminates the stream. It must never be retried from the start. */
static int send_packets(int fd, uint64_t sequence, const uint8_t *data, size_t size,
                        int end, int use_segmentation, unsigned payload)
{
#ifndef UDP_SEGMENT
    (void)use_segmentation;
#endif
    if ((payload != PAYLOAD && payload != 8950) || !size || size % 5 || (!end && size % payload))
        return EINVAL;
    while (size) {
        struct mmsghdr messages[BATCH] = {0};
        uint8_t headers[BATCH][HEADER];
        struct iovec vectors[BATCH][2];
        unsigned count = 0;
        while (count < BATCH && size) {
            size_t n = size < payload ? size : payload;
            uint8_t *h = headers[count];
            put16(h, 0xe7ad);
            h[2] = 1;
            h[3] = 4;
            put32(h + 4, (uint32_t)sequence);
            put32(h + 8, 40000000);
            put16(h + 12, n);
            put16(h + 14, (sequence == 0) | ((end && size == n) ? 2 : 0));
            vectors[count][0] = (struct iovec){h, HEADER};
            vectors[count][1] = (struct iovec){(void *)data, n};
            messages[count].msg_hdr.msg_iov = vectors[count];
            messages[count].msg_hdr.msg_iovlen = 2;
            count++;
            sequence++;
            size -= n;
            data += n;
        }
#ifdef UDP_SEGMENT
        /* Linux can segment a single large submission into independent MTU-sized
         * UDP datagrams. Each segment still has its own ethadc header. */
        if (use_segmentation && count > 1) {
            struct iovec batch[BATCH * 2];
            for (unsigned i = 0; i < count; ++i) {
                batch[2*i] = vectors[i][0];
                batch[2*i+1] = vectors[i][1];
            }
            union { struct cmsghdr align; char data[CMSG_SPACE(sizeof(uint16_t))]; } control = {0};
            struct msghdr msg = {0};
            msg.msg_iov = batch;
            msg.msg_iovlen = 2 * count;
            msg.msg_control = control.data;
            msg.msg_controllen = sizeof control.data;
            struct cmsghdr *c = CMSG_FIRSTHDR(&msg);
            c->cmsg_level = IPPROTO_UDP;
            c->cmsg_type = UDP_SEGMENT;
            c->cmsg_len = CMSG_LEN(sizeof(uint16_t));
            const uint16_t segment = HEADER + payload;
            memcpy(CMSG_DATA(c), &segment, sizeof segment);
            ssize_t rc;
            do { rc = sendmsg(fd, &msg, MSG_NOSIGNAL); } while (rc < 0 && errno == EINTR);
            if (rc >= 0)
                continue;
            if (errno != EINVAL && errno != EIO && errno != ENOPROTOOPT &&
                errno != EOPNOTSUPP && errno != EMSGSIZE)
                return errno;
        }
#endif
        for (unsigned i = 0; i < count;) {
            int sent = sendmmsg(fd, messages + i, count - i, MSG_NOSIGNAL);
            if (sent < 0 && errno == EINTR)
                continue;
            if (sent <= 0)
                return sent ? errno : EIO;
            i += (unsigned)sent;
        }
    }
    return 0;
}

int ethadc_send(int fd, uint64_t sequence, const uint8_t *data, size_t size, int end)
{
    return send_packets(fd, sequence, data, size, end, 1, PAYLOAD);
}

int ethadc_send_mmsg(int fd, uint64_t sequence, const uint8_t *data, size_t size, int end)
{
    return send_packets(fd, sequence, data, size, end, 0, PAYLOAD);
}

int ethadc_send_jumbo(int fd, uint64_t sequence, const uint8_t *data, size_t size, int end)
{
    return send_packets(fd, sequence, data, size, end, 0, 8950);
}
