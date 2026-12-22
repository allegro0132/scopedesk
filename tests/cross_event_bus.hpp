#pragma once
#include "cross_bus.hpp"
#include "events_bus.hpp"
#include "../Driver/Trigger/CrossEvents.hpp"

// One PCI configuration space and one monotonic clock serve the trigger,
// the engine and the stream. No notifications are delivered to the ADC.
template<bool Tx>
struct CrossBus : EventsBus {
    SyncBus<Tx> board;
    unsigned confirmations=0, scenario=0, parked=0;
    PXIeBarrier page{};
    CrossBus() {
        queuedWithoutCredit=true; num=8; time=board.time;
    }
    void delayUS(unsigned us) {
        if (cmd==2 && us==200) {
            assert(!Tx && scenario>=6 && confirmations==2 && !installed && !grants && !startedOnce &&
                   board.arm && board.latched && !reg(0x26810) && reg(0xa4)==originalMode);
            time+=us;
            if (++parked==10) {
                if (scenario==6) assert(PXIeAnswer(&page,PXIeWaiting(&page)));
                if (scenario==7) PXIeCancel(&page);
                if (scenario==9) page.released=9;
                if (scenario==10) page.waiting++;
            }
            return;
        }
        if (cmd==2) {
            board.time=time; board.delayUS(us); time=board.time;
        } else EventsBus::delayUS(us);
    }
    void ConfigurationWrite16(unsigned a,uint16_t v) {
        if (v==6) assert(board.received==board.expectedSlots && board.arm && board.latched && confirmations==2 &&
                         !grants && board.txWrites==(Tx?3u:0u) && (!Tx || !board.reg(trig::tx)));
        EventsBus::ConfigurationWrite16(a,v);
        board.cmd=cmd;
    }
    void MemoryWrite64(unsigned b,unsigned a,uint64_t v) {
        if (v) assert(board.latched && board.arm && confirmations==2);
        EventsBus::MemoryWrite64(b,a,v);
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        if (a<0x20000 || a==0x24800 || a>=0x26800) {
            EventsBus::MemoryRead32(b,a,v);
            if (*v==UINT32_MAX) return;
            if (a==0x22a0 && !startedOnce) *v=16;
            if (a==0x26810 && enabled && !grants && scenario==1) *v=8;
            if (a==0x26810 && confirmations==2 && scenario==2) *v=8;
            return;
        }
        assert(cmd==2);
        board.time=time;
        board.MemoryRead32(b,a,v);
        time=board.time;
        if (a==0x210a4 && confirmations==2 && scenario==3) *v=1;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        if (a<0x20000 || a==0x26800 || a==0x26810 || a==0x26818 || a==0x26904) {
            if (a==0x26800 && v==0x100) assert(!board.armed && cmd==2 && !installed);
            if (a==0x26810 || (a==0x2258 && v==5))
                assert(board.latched && board.arm && board.received==board.expectedSlots && confirmations==2);
            EventsBus::MemoryWrite32(b,a,v);
            if (a==0x26810 && !fault) {
                constexpr uint64_t words[]={100000,1600000,1600000,1670001,1793599,3193600,3193600,1570002};
                constexpr unsigned t[]={2,3,7,4};
                for (unsigned i=0;i<8;++i) {
                    const auto tag=scenario==4 && !i ? 5u : t[i%4];
                    const auto value=scenario==5 && i==7 ? 3u : words[i];
                    pxie::putLE64(data[0]+i*8,(uint64_t(tag)<<61)|value);
                }
            }
            return;
        }
        assert(cmd==2);
        if (a==0x20184 && v==1) assert(enabled && !grants && !startedOnce);
        if (a==0x20184 && v==0x24 && board.armed) assert(!startedOnce || stoppedOnce);
        board.time=time;
        board.MemoryWrite32(b,a,v);
        if (a==0x21098 && v==1 && board.received==board.expectedSlots && board.arm) ++confirmations;
        time=board.time;
    }
};
