#pragma once
#include "../../Shared/Headers/TriggerBarrier.h"

// Five CPU-only tickets per authenticated connection. No DMA page,
// signal timing or register value is taken from the peer. A ticket can
// release the next check, never manufacture the five FPGA events.
namespace topaz::clockPulse {
struct Gate {
    static constexpr uint32_t line=0x20a10,drive=0x102,disable=2;
    static constexpr unsigned steps=5;
    PXIeBarrier *pages=nullptr;
    uint32_t role=0,passed=0,echo=0,proof=0;
    uint64_t opened[steps]{},closed[steps]{};
    bool attempted=false,dropped=false,cleared=false;
    bool paired() const {return role!=0;}
    bool source() const {return role==PXIeLiveBusSource;}
    bool listener() const {return role==PXIeLiveBusListener;}
    bool fresh() const {
        if (passed || proof || attempted || dropped || cleared) return false;
        if (!paired()) return !pages;
        if ((!source() && !listener()) || !pages) return false;
        for (unsigned i=0;i<6;++i)
            if (PXIeWaiting(pages+i) || PXIeReleased(pages+i)) return false;
        return true;
    }
    bool intact() const {
        if (!pages || passed>steps) return false;
        for (unsigned i=0;i<passed;++i)
            if (!opened[i] || opened[i]!=PXIeWaiting(pages+i) || opened[i]!=PXIeReleased(pages+i))
                return false;
        for (unsigned i=passed;i<6;++i)
            if (PXIeWaiting(pages+i) || PXIeReleased(pages+i)) return false;
        return true;
    }
    template<class Timer,class Guard>
    bool wait(Timer &t,unsigned step,Guard online) {
        if (!paired() || step!=passed || step>=steps || !intact()) return false;
        const auto now=t.nowUS();
        if (!now || (step && (now<closed[step-1] || now-opened[0]>=60000))) return false;
        cross::Barrier gate{pages+step};
        auto guard=[&]() {
            return online() && t.nowUS()-now<(step==2?8000u:15000u) &&
                   (!step || t.nowUS()-opened[0]<60000);
        };
        if (!gate.wait(now,t,guard) || !guard()) return false;
        opened[step]=now;
        closed[step]=gate.confirmed;
        ++passed;
        return intact();
    }
    template<class C> bool enable(C &c) {
        if (passed!=1 || attempted || proof || !intact()) return false;
        uint32_t value=0;
        if (!c.get(line,value) || value) return false;
        proof|=1;
        if (source()) {
            if (!c.put(line,drive)) return false;
            attempted=true;
        }
        if (!c.get(line,echo) || (echo && (!source() || echo!=drive))) return false;
        proof|=2;
        return true;
    }
    template<class C> bool active(C &c) const {
        uint32_t value=0;
        return (proof&3)==3 && source()==attempted && !dropped && !cleared &&
            c.get(line,value) && value==echo;
    }
    // Follow the NI disable operation with a separate clear after
    // TDCArm is disconnected. Cleanup issues each write at most once.
    template<class C> bool drop(C &c) {
        if (dropped || !attempted) return true;
        if (!c.put(line,disable)) return false;
        dropped=true;
        return true;
    }
    template<class C> bool clear(C &c) {
        if (cleared) return (proof&12)==12;
        if (attempted && !c.put(line,0)) return false;
        cleared=true;
        for (unsigned i=0;i<2 && !c.lost;++i) {
            uint32_t v=0;
            if (c.get(line,v) && !v) proof|=4u<<i;
        }
        return (proof&12)==12;
    }
    bool sealed() const {
        return paired() ? (passed==steps && intact() && source()==attempted &&
            source()==dropped && cleared && proof==15):fresh();
    }
    uint32_t code() const {
        return (role<<4) | (echo?0x40u:0u);
    }
};
} // namespace topaz::clockPulse
