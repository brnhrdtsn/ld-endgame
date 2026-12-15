/* Experimental policy, not wired into the boot firmware. */
#ifndef ENDGAME_F2SDRAM_H
#define ENDGAME_F2SDRAM_H

enum endgame_bridge_state {
    ENDGAME_BRIDGE_BOOT, ENDGAME_BRIDGE_LIVE,
    ENDGAME_BRIDGE_STOPPED, ENDGAME_BRIDGE_FAILED
};

/* Caller must serialize all calls and exclusively own reset-manager controls.
 * State lasts for this firmware instance. Reloading firmware is NOT proof of a
 * fresh FPGA epoch: integration must establish full configuration provenance.
 */
int endgame_f2sdram_enable(void);
int endgame_f2sdram_disable(void);
enum endgame_bridge_state endgame_f2sdram_state(void);
#endif
