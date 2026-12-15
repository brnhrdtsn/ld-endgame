#pragma once
/* Host model selects the actual Agilex 5 register definitions without CPU
 * exception-level/MMU headers. Unused CPU-entry code is discarded at link time.
 */
#include <stdint.h>
#include <stdbool.h>
#include <stddef.h>
#include <lib/utils_def.h>
#define PLAT_SOCFPGA_STRATIX10 1
#define PLAT_SOCFPGA_AGILEX 2
#define PLAT_SOCFPGA_N5X 3
#define PLAT_SOCFPGA_AGILEX5 4
#define PLAT_SEC_ENTRY 0 /* Unused CPU entrypoint; never accessed by this test. */
#include "socfpga_plat_def.h"
