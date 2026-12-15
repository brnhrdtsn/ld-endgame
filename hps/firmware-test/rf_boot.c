#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <lib/spinlock.h>
#include "endgame_bridge_service.h"
#include "endgame_f2sdram.h"

int endgame_rf_cold_boot(void);
static uint32_t req, ack=4, rst=15, en=4, reason=4U<<29, audio[22], replay[16], rf[32];
static unsigned openings;
static uint32_t bridge_control = 0x80;
static bool locked;
static const char *scenario;
static bool is(const char *name) {return strcmp(name,scenario)==0;}
void spin_lock(spinlock_t *p) {(void)p; assert(!locked); locked=true;}
void spin_unlock(spinlock_t *p) {(void)p; assert(locked); locked=false;}
int endgame_boot_bridges_enable(uint32_t mask) {assert(locked && mask==3); rst &= ~3U; return 0;}
static uint32_t *reg(uintptr_t a)
{
    if(a==0x10d11014) return &req;
    if(a==0x10d11018) return &ack;
    if(a==0x10d1102c) return &rst;
    if(a==0x10d11010) return &en;
    if(a==0x10d1220c) return &reason;
    if(a==0x10d1214c) return &bridge_control;
    if(a>=0x20021000 && a<0x20021058) return &audio[(a-0x20021000)/4];
    if(a>=0x20020000 && a<0x20020040) return &replay[(a-0x20020000)/4];
    if(a>=0x20023000 && a<0x20023080) return &rf[(a-0x20023000)/4];
    assert(0); return NULL;
}
uint32_t mmio_read_32(uintptr_t a) {return *reg(a);}
void mmio_write_32(uintptr_t a,uint32_t v)
{
    if(a==0x10d11018) {ack &= ~v; return;}
    if(a==0x10d11014) {
        req=v;
        if (is("lost_rf_request")) req &= ~0x1000U;
        ack |= req & (is("no_rf_flush")?0x804U:is("no_audio_flush")?0x1004U:0x1804U);
        return;
    }
    if(a==0x10d11010) {en=v; return;}
    if(a==0x10d1214c) {
        assert(rst==0 && req==0 && ack==0 && openings==1 && v==0x81);
        if (!is("lost_enable")) bridge_control=v;
        return;
    }
    if(a==0x10d1102c) {
        if ((v&12)==0) {
            assert(rst==12 && req==0 && ack==0 && (en&0x1804)==0x1804);
            assert(audio[3]==UINT32_MAX && audio[4]==UINT32_MAX);
            ++openings;
        } else assert((v&12)==12 && req==0x1804 && ack==0x1804);
        rst=v;
        if (is("late_ack") && !rst) ack=0x1000;
        return;
    }
    assert((a==0x2002100c || a==0x20021010) && v==UINT32_MAX);
    *reg(a)=v;
}
void udelay(unsigned long n) {(void)n;}
int main(int argc,char **argv)
{
    assert(argc==2); scenario=argv[1];
    audio[0]=0x31545355; audio[1]=4; audio[7]=16384; audio[8]=64;
    audio[15]=0x10002; audio[20]=3; audio[21]=0x10003;
    replay[0]=0x52465331; replay[1]=0x88;
    rf[16]=0x31454352; rf[17]=0x10000; rf[6]=0x40; rf[31]=8;
    if(is("warm_boot")) reason=0;
    if(is("partial_reset")) rst=7;
    if(is("used_audio")) audio[3]=1;
    if(is("wrong_rf")) rf[16]=0;
    if(is("old_rf")) rf[10]=3;
    if(is("pending")) rf[6]=0x42;
    if(is("active")) rf[31]=1;
    assert(endgame_bridge_smc(3,4)<0 && endgame_bridge_smc(3,8)<0 && endgame_bridge_smc(3,12)<0);
    int result=endgame_rf_cold_boot();
    bool fail_drain=is("no_rf_flush") || is("no_audio_flush") || is("lost_rf_request");
    if(is("clean") || fail_drain) {
        assert(result==0 && rst==0 && bridge_control==0x81 && openings==1 && endgame_rf_cold_boot()<0);
        assert(endgame_bridge_smc(3,8)==0 && openings==1);
        result=endgame_bridge_smc(2,8);
        assert(fail_drain ? (result<0 && rst==0) : (result==0 && rst==12));
        assert(endgame_bridge_smc(3,8)<0 && openings==1);
    } else {
        assert(result<0 && bridge_control==0x80 && endgame_bridge_smc(3,8)<0);
        assert(openings==(unsigned)(is("lost_enable") || is("late_ack")));
    }
    printf("PASS %s\n",scenario);
}
