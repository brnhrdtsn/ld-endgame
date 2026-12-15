/* Read-only observer for the DE25 RF recorder status and completion tag.
 * Timestamp both sides of every observed transition. Emit after capture. */
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

struct edge {
    uint64_t before, after;
    uint32_t status, tag;
};
static struct edge edges[48000];

static uint64_t now(void)
{
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) exit(1);
    return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

int main(int argc, char **argv)
{
    if (argc != 2) return 2;
    int fd = open("/dev/mem", O_RDONLY | O_SYNC);
    if (fd < 0) { perror("open"); return 1; }
    volatile const uint32_t *regs = mmap(NULL, 4096, PROT_READ, MAP_SHARED, fd, 0x20023000);
    close(fd);
    if (regs == MAP_FAILED) { perror("mmap"); return 1; }
    if (regs[16] != 0x31454352u || regs[17] != 0x10000u || regs[6] != 64) return 3;
    FILE *out = fopen(argv[1], "wx");
    if (!out) { perror("output"); return 1; }
    puts("OBSERVER_READY"); fflush(stdout);
    uint64_t previous_read = now(), deadline = previous_read + 20000000000ULL;
    uint32_t last = 64;
    size_t n = 0;
    int active = 0, ended = 0;
    while (now() < deadline && n < sizeof(edges)/sizeof(edges[0])) {
        uint64_t begin = now();
        uint32_t status = regs[6];
        uint64_t end = now();
        if (status != last) {
            uint32_t tag = (status & 4) ? regs[7] : 0;
            edges[n++] = (struct edge){previous_read, end, status, tag};
            last = status;
        }
        previous_read = begin;
        if (status & 1) active = 1;
        if (active && !(status & 1)) { ended = 1; break; }
        if (active) {
            while (now() - begin < 12000) {}
        } else {
            struct timespec sleep = {0, 100000};
            nanosleep(&sleep, NULL);
        }
    }
    fprintf(out, "lo_ns,hi_ns,status,tag\n");
    for (size_t i=0; i<n; ++i)
        fprintf(out, "%" PRIu64 ",%" PRIu64 ",%u,%u\n", edges[i].before,
                edges[i].after, edges[i].status, edges[i].tag);
    if (fclose(out)) return 1;
    return ended ? 0 : 4;
}
