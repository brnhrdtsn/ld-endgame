/* Actual candidate C with the pinned vendor register definitions. */
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <platform_def.h>
#include <lib/mmio.h>
#include "socfpga_reset_manager.h"
#include "endgame_f2sdram.h"

#ifdef ENDGAME_SERVICE_TEST
int integration_enable(void);
int integration_disable(void);
void integration_preflight(void);
void integration_check_locked(void);
void integration_live_check(void);
#define endgame_f2sdram_enable integration_enable
#define endgame_f2sdram_disable integration_disable
#endif

#define FR RSTMGR_HDSKREQ_FPGAHSREQ
#define QR RSTMGR_HDSKREQ_F2SDRAM0REQ
#define FA RSTMGR_HDSKACK_FPGAHSACK
#define QA RSTMGR_HDSKACK_F2SDRAM0ACK
#define BR RSTMGR_BRGMODRST_F2SSDRAM0
#define OTHER (1U << 20)

static uint32_t req = OTHER, en = OTHER, rst = OTHER | BR;
static const char *scenario;
static unsigned long elapsed, fpga_at, flush_at;
static unsigned writes, reset_assertions, flush_requests;
static int active;
static FILE *trace;
static int is(const char *name) { return strcmp(scenario, name) == 0; }

static uint32_t ack(void)
{
    uint32_t value = 0;
    if (is("stale-fpga") || (active && is("late-stale-fpga"))) value |= FA;
    if (is("stale-flush") || (active && is("late-stale-flush"))) value |= QA;
    if ((req & FR) && elapsed >= fpga_at + 7 && !is("missing-fpga")) value |= FA;
    if ((req & QR) && elapsed >= flush_at + 11 && !is("missing-flush")) value |= QA;
    if ((req & QR) && is("lost-fpga")) value &= ~FA;
    return value;
}

uint32_t mmio_read_32(uintptr_t addr)
{
#ifdef ENDGAME_SERVICE_TEST
    integration_check_locked();
#endif
    if (addr == SOCFPGA_RSTMGR(HDSKREQ)) return req;
    if (addr == SOCFPGA_RSTMGR(HDSKEN)) return en;
    if (addr == SOCFPGA_RSTMGR(BRGMODRST)) return rst;
    assert(addr == SOCFPGA_RSTMGR(HDSKACK));
    return ack();
}

void mmio_write_32(uintptr_t addr, uint32_t value)
{
#ifdef ENDGAME_SERVICE_TEST
    integration_check_locked();
#endif
    ++writes;
    assert(value & OTHER); /* unrelated controls preserved */
    if (addr == SOCFPGA_RSTMGR(HDSKREQ)) {
        if ((value & FR) && !(req & FR)) fpga_at = elapsed;
        if ((value & QR) && !(req & QR)) {
            assert(ack() & FA); /* no hard flush before FPGA drain */
            ++flush_requests;
            flush_at = elapsed;
        }
        if (!is("request-write-failure") && !(is("flush-write-failure") && (value & QR))) req = value;
    } else if (addr == SOCFPGA_RSTMGR(HDSKEN)) {
        if (!is("enable-write-failure")) en = value;
    } else {
        assert(addr == SOCFPGA_RSTMGR(BRGMODRST));
        if ((value & BR) && !(rst & BR)) {
            assert((ack() & (FA | QA)) == (FA | QA));
            ++reset_assertions;
        } else {
            assert(!(req & (FR | QR))); /* startup emits no handshake */
        }
        if (!is("release-write-failure") && !is("reset-write-failure")) rst = value;
        else if (is("reset-write-failure") && !(value & BR)) rst = value;
    }
    if (trace) fprintf(trace, "%lu %u %u %u\n", elapsed,
                       !!(req & FR), !!(req & QR), !!(rst & BR));
}

void udelay(unsigned long usec) { elapsed += usec; }

int main(int argc, char **argv)
{
    assert(argc == 2 || argc == 3);
    scenario = argv[1];
#ifdef ENDGAME_SERVICE_TEST
    integration_preflight();
    assert(writes == 0);
#endif
    if (argc == 3) {
        trace = fopen(argv[2], "w");
        assert(trace);
    }
    if (is("inherited-request")) req |= FR;
    if (is("already-released")) rst &= ~BR;
    if (is("disable-before-enable")) assert(endgame_f2sdram_disable() < 0);
    int result = endgame_f2sdram_enable();
    if (is("stale-fpga") || is("stale-flush") || is("inherited-request") ||
        is("already-released") || is("release-write-failure") || is("disable-before-enable")) {
        assert(result < 0 && endgame_f2sdram_state() == ENDGAME_BRIDGE_FAILED);
        assert(writes == (unsigned)is("release-write-failure"));
    } else {
        assert(result == 0 && writes == 1 && req == OTHER);
        assert(endgame_f2sdram_enable() == 0 && writes == 1);
#ifdef ENDGAME_SERVICE_TEST
        integration_live_check();
        assert(writes == 1);
#endif
        udelay(50); /* modeled active acquisition before quiescence */
        active = 1;
        if (is("unexpected-reset")) rst |= BR;
        result = endgame_f2sdram_disable();
        if (is("clean")) {
            assert(result == 0 && endgame_f2sdram_state() == ENDGAME_BRIDGE_STOPPED);
            assert(reset_assertions == 1 && flush_requests == 1);
            assert((req & (FR | QR)) == (FR | QR));
            assert(elapsed == 1068);
        } else {
            assert(result < 0 && endgame_f2sdram_state() == ENDGAME_BRIDGE_FAILED);
            assert(reset_assertions == (unsigned)is("reset-write-failure"));
            if (is("missing-fpga")) assert(!flush_requests && elapsed == 300050);
            if (is("missing-flush")) assert(flush_requests == 1 && elapsed == 300057);
        }
    }
    unsigned saved = writes;
    assert(endgame_f2sdram_enable() < 0);
    assert(endgame_f2sdram_disable() < 0);
    assert(writes == saved); /* no retry clears evidence or releases reset */
    if (trace) assert(fclose(trace) == 0);
    printf("PASS policy %s: state=%d writes=%u reset_assertions=%u wait_us=%lu\n",
           scenario, endgame_f2sdram_state(), writes, reset_assertions, elapsed);
    return 0;
}
