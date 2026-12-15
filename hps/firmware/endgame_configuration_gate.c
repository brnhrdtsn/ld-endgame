#include "endgame_bridge_service.h"

/* Keep this qualification boundary independently inspectable with TF-A LTO. */
__attribute__((noipa)) bool endgame_fresh_configuration(void)
{
    /* There is no qualified HPS/SDM-to-FPGA epoch handoff yet. Never infer one
     * from a CPU restart, FPGA-ready bit, or asserted hard bridge reset. */
    return false;
}
