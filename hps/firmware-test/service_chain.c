/* Host execution of extracted, otherwise unchanged patched caller bodies.
 * CPU entry, SMC transport and locking primitives are modeled, not emulated. */
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <stdio.h>
#include <pthread.h>
#include <lib/spinlock.h>
#include "endgame_bridge_service.h"

typedef uint64_t u64;
struct cmd_tbl { int unused; };
#define CONFIG_XPL_BUILD 0
#define CONFIG_SPL_ATF 1
#define IS_ENABLED(x) (x)
#define BIT(x) (1U << (x))
#define ARRAY_SIZE(x) (sizeof(x) / sizeof((x)[0]))
#define EPERM 1
#define CMD_RET_USAGE -1
#define CMD_RET_FAILURE 1
#define INTEL_SIP_SMC_HPS_SET_BRIDGES 0xC2000032U
#define INTEL_SIP_SMC_STATUS_OK 0
#define INTEL_SIP_SMC_STATUS_ERROR 4

static bool gate, ready = true;
static pthread_mutex_t host_lock = PTHREAD_MUTEX_INITIALIZER;
static _Thread_local bool held;
unsigned firmware_errors;

void spin_lock(spinlock_t *lock)
{
    (void)lock;
    assert(!held && pthread_mutex_lock(&host_lock) == 0);
    held = true;
}
void spin_unlock(spinlock_t *lock)
{
    (void)lock;
    assert(held);
    held = false;
    assert(pthread_mutex_unlock(&host_lock) == 0);
}
bool endgame_fresh_configuration(void) { assert(held); return gate; }
void integration_check_locked(void) { assert(held); }
static int is_fpga_config_ready(void) { return ready; }
static unsigned long hextoul(const char *text, char **end) { return strtoul(text, end, 16); }
uint32_t intel_hps_set_bridges(uint64_t enable, uint64_t mask);
int socfpga_bridges_enable(uint32_t mask);
int socfpga_bridges_disable(uint32_t mask);
static int invoke_smc(unsigned int fid, u64 *args, unsigned int count,
                      void *result, unsigned int result_count)
{
    assert(fid == INTEL_SIP_SMC_HPS_SET_BRIDGES && count == 2);
    assert(result == NULL && result_count == 0);
    return intel_hps_set_bridges(args[0], args[1]);
}

#include "integration_functions.inc"

int integration_enable(void)
{
    char *args[] = {"bridge", "enable", "8"};
    return do_bridge(NULL, 0, 3, args) == 0 ? 0 : -1;
}
int integration_disable(void)
{
    char *args[] = {"bridge", "disable", "8"};
    return do_bridge(NULL, 0, 3, args) == 0 ? 0 : -1;
}
static void *repeat_enable(void *unused)
{
    (void)unused;
    for (unsigned i = 0; i < 64; ++i) assert(integration_enable() == 0);
    return NULL;
}
void integration_live_check(void)
{
    pthread_t first, second;
    assert(pthread_create(&first, NULL, repeat_enable, NULL) == 0);
    assert(pthread_create(&second, NULL, repeat_enable, NULL) == 0);
    assert(pthread_join(first, NULL) == 0);
    assert(pthread_join(second, NULL) == 0);
}
void integration_preflight(void)
{
    /* The actual build keeps this gate false permanently. Only this model
     * supplies the successful configuration event for exercising the policy. */
    assert(integration_enable() < 0);
    assert(socfpga_bridges_enable(8) < 0);
    assert(socfpga_bridges_enable(9) < 0);
    assert(socfpga_bridges_disable(9) < 0);
    assert(intel_hps_set_bridges(3, 0x100000008ULL) == INTEL_SIP_SMC_STATUS_ERROR);
    assert(intel_hps_set_bridges(0x100000003ULL, 8) == INTEL_SIP_SMC_STATUS_ERROR);
    assert(intel_hps_set_bridges(1, 8) == INTEL_SIP_SMC_STATUS_ERROR);
    assert(intel_hps_set_bridges(3, 9) == INTEL_SIP_SMC_STATUS_ERROR);
    assert(intel_hps_set_bridges(3, 0) == INTEL_SIP_SMC_STATUS_ERROR);
    char *args[] = {"bridge", "enable"};
    assert(do_bridge(NULL, 0, 2, args) == CMD_RET_FAILURE);
    char *bad[] = {"bridge", "enable", "100000008"};
    assert(do_bridge(NULL, 0, 3, bad) == CMD_RET_USAGE);
    bad[2] = "8junk";
    assert(do_bridge(NULL, 0, 3, bad) == CMD_RET_USAGE);
    bad[2] = "";
    assert(do_bridge(NULL, 0, 3, bad) == CMD_RET_USAGE);
    ready = false;
    assert(integration_enable() < 0);
    ready = true;
    gate = true;
}
