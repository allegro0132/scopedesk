#pragma once
#include <iostream>
#include "edge_fast_bus.hpp"
#include "cross_event_bus.hpp"
#include "../Driver/Tomic/TomicCoupled.hpp"
namespace co=analog::coupled;

// Simulate clocks with different origins at the nominal 156.25 MHz.
// The receiver sees the two actual step instants from the source model.
static uint64_t ticks(uint64_t us) { return us*625/4; }
static void stamp(uint8_t *dst,uint64_t origin,uint64_t start,uint64_t first,uint64_t second,bool tdc,
                  unsigned lead=160000,unsigned trail=170001) {
    const auto a=ticks(start)+origin,x=ticks(first)+origin,y=ticks(second)+origin;
    const auto b=x+trail+282;
    assert(x>=a+lead && y>=b+lead);
    unsigned n=0;
    auto tag=[&](unsigned t,uint64_t v) { pxie::putLE64(dst+8*n++,(uint64_t(t)<<61)|v); };
    for (unsigned i=0;i<2;++i) {
        const auto s=i ? b:a,r=i ? y:x;
        tag(2,s); tag(3,r); tag(7,r);
        if (tdc) tag(5,((r-19)<<12)|0x076);
        tag(4,r-s+trail+2);
    }
}

struct ExportBus : FastBus {
    PXIeBarrier readyGate{},ack{};
    uint64_t began=0,edge[2]{},masterOn=0,masterOff=0;
    unsigned mode=0,tx=0,rx=0,checks[2]{};
    ExportBus():FastBus(false) { liveReceiver=true; }
    void delayUS(unsigned us) {
        if (cmd!=2 || us!=200) return FastBus::delayUS(us);
        assert(!startedOnce && !grants && !installed && !board.reg(trig::tx));
        time+=us;
        const bool second=PXIeWaiting(&ack)!=0;
        auto &handoff=second ? ack:readyGate;
        assert(PXIeWaiting(&handoff));
        if (++checks[second]==(second ? 60:46)) {
            if (mode==(second ? 4u:1u)) return;
            if (mode==(second ? 5u:2u)) { PXIeCancel(&handoff);return; }
            if (mode==(second ? 6u:3u)) { handoff.released=1;return; }
            assert(PXIeAnswer(&handoff,PXIeWaiting(&handoff)));
        }
    }
    void ConfigurationWrite16(unsigned a,uint16_t v) {
        if (v==6) {
            assert(!masterOn && rx==2 && tx==3 && !board.reg(trig::tx) && !mode);
            masterOn=time;
        }
        if (v==2 && masterOn && !masterOff) masterOff=time;
        FastBus::ConfigurationWrite16(a,v);
    }
    void MemoryRead32(unsigned bar,unsigned a,uint32_t *v) {
        FastBus::MemoryRead32(bar,a,v);
        if (*v==UINT32_MAX) return;
        if (mode==7 && a==trig::tx && tx==1) *v=1;
        if (mode==8 && a==trig::tx && tx==3) *v=1;
        if (a==0x2109c && board.armed && board.records<2) {
            const uint64_t base=board.records ? ticks(edge[0])+170283:ticks(began);
            assert(began && ticks(time)>base);
            *v=uint32_t((ticks(time)-base)*64);
        }
    }
    void MemoryWrite32(unsigned bar,unsigned a,uint32_t v) {
        if (a==trig::rx && (v==co::routedRX || (rx==1 && v==analog::analogRx))) {
            assert(cmd==2 && !installed && !board.reg(trig::tx));
            if (!rx) assert(!board.arm && !tx && board.reg(trig::rx)==analog::analogRx);
            else assert(!tx || tx==3);
            ++rx;
            board.reg(a)=v;
            return;
        }
        if (a==trig::tx) {
            assert(cmd==2 && !installed && tx<3 && rx==1 && board.arm);
            assert(v==(tx==0 ? cross::enabled:tx==1 ? cross::disabled:0u));
            assert(PXIeWaiting(&readyGate) && PXIeWaiting(&readyGate)==PXIeReleased(&readyGate));
            if (!tx) assert(!board.records && board.steps==1 && board.reg(trig::rx)==co::routedRX);
            ++tx;
            board.reg(a)=v;
            return;
        }
        const unsigned before=board.records;
        FastBus::MemoryWrite32(bar,a,v);
        if (a==0x20184 && v==1) began=time;
        if (board.records>before) {
            assert(before<2 && tx==1 && !grants && !installed);
            edge[before]=time;
        }
        if (a==0x26810 && !fault) stamp(data[0],100000,began,edge[0],edge[1],true);
    }
};

struct ReceiverBus : CrossBus<false> {
    uint64_t canRelease=0;
    unsigned mode=0;
    void delayUS(unsigned us) {
        if (cmd!=2 || us!=200) return CrossBus::delayUS(us);
        assert(!installed && !grants && confirmations==2 && !startedOnce && !reg(0x26810));
        time+=us;
        if (time>=canRelease && mode!=2) {
            if (mode==3) PXIeCancel(&page);
            else assert(PXIeAnswer(&page,PXIeWaiting(&page)));
        }
    }
    void MemoryWrite32(unsigned bar,unsigned a,uint32_t v) {
        CrossBus::MemoryWrite32(bar,a,v);
        if (a==0x26810 && !fault) {
            stamp(data[0],45000000,board.epoch,board.incoming[0],board.incoming[1],false,board.expectedPre,board.expectedPost);
            if (mode==4) pxie::putLE64(data[0],0);
        }
    }
};

