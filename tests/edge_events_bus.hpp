#pragma once
#include "edge_bus.hpp"
#include "events_bus.hpp"
#include "../Driver/Tomic/TomicEdgeDMA.hpp"

struct EdgeBus: EventsBus {
    InputBus board;
    unsigned confirm=0,scenario=0;
    explicit EdgeBus(bool second):board(second) {
        queuedWithoutCredit=true;
        num=10;
        board.ringMode=true;
        time=board.time=1000000;
    }
    void delayUS(unsigned us) {
        if (cmd==2) {
            board.time=time;
            board.delayUS(us);
            time=board.time;
        } else EventsBus::delayUS(us);
    }
    void ConfigurationWrite16(unsigned a,uint16_t value) {
        if (value==6) {
            assert(!grants && confirm==2 && board.latched && board.arm && board.records==board.expectedSlots &&
                   board.steps==(board.burstChecks ? 5*board.expectedSlots-3:7u) && board.reg(0x20e00)==analog::analogClock);
        }
        EventsBus::ConfigurationWrite16(a,value);
        board.cmd=cmd;
    }
    void MemoryWrite64(unsigned b,unsigned a,uint64_t v) {
        if (v) assert(board.latched && board.arm && confirm==2);
        EventsBus::MemoryWrite64(b,a,v);
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        if (a<0x20000 || a==0x24800 || a>=0x26800) {
            EventsBus::MemoryRead32(b,a,v);
            if (*v==UINT32_MAX) return;
            if (a==0x22a0 && !startedOnce) *v=16;
            if (a==0x26810 && enabled && !grants && scenario==1) *v=8;
            if (a==0x26810 && confirm==2 && scenario==2) *v=8;
            if (a==0x22a0 && confirm==2 && !startedOnce && scenario==3) *v=32;
            return;
        }
        assert(cmd==2);
        board.time=time;
        board.MemoryRead32(b,a,v);
        time=board.time;
        if (a==0x210a4 && confirm==2 && scenario==4) *v=1;
        if (a==0x201f8 && confirm==2 && scenario==5) *v=0x403;
        if (a==0x20e00 && confirm==2 && !startedOnce && scenario==6) *v=0x10df;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        if (a<0x20000 || a==0x26800 || a==0x26810 || a==0x26818 || a==0x26904) {
            if (a==0x26800 && v==0x100) assert(!board.armed && cmd==2 && !installed);
            if (a==0x26810 || (a==0x2258 && v==5))
                assert(confirm==2 && board.latched && board.arm && board.records==board.expectedSlots);
            EventsBus::MemoryWrite32(b,a,v);
            if (a==0x26810 && !fault) {
                // Deliberately deliver record 2 start before record 1 stop.
                constexpr unsigned tags[]={2,3,7,5,2,4,3,7,4,5};
                constexpr uint64_t r0=5100000,r1=15100312;
                constexpr uint64_t values[]={100000,r0,r0,(r0+3)*4096+0xac,10000000,4137,
                                              r1,r1,4217,(r1+2)*4096+0xa32};
                for (unsigned i=0;i<10;++i) {
                    const auto t=scenario==7 && i==3 ? 7u : tags[i];
                    const auto x=scenario==8 && i==5 ? 3u : values[i];
                    pxie::putLE64(data[0]+8*i,(uint64_t(t)<<61)|x);
                }
            }
            return;
        }
        assert(cmd==2);
        if (a==0x20184 && v==1) assert(enabled && !grants && !startedOnce);
        if (a==0x20184 && v==0x24 && board.armed) assert(!startedOnce || stoppedOnce);
        board.time=time;
        board.MemoryWrite32(b,a,v);
        if (a==0x21098 && v==1 && board.records==board.expectedSlots && board.arm) ++confirm;
        time=board.time;
    }
};
