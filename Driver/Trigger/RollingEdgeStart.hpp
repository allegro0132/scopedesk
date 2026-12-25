#pragma once
#include "../Tomic/TomicComparatorStart.hpp"

namespace topaz::stream {

// Model-only: one local comparator START, no signal export, no REF pulse.
// The first moving cursor is evidence of launch, not a TDC timestamp.
struct RollingEdgeStart {
    static constexpr bool gated=true;
    static constexpr unsigned limitUS=40000;
    unsigned before=0,selected=0,after=0,polls=0,waiting=0;
    uint64_t cursor=0;
    bool routed=false,clock=false,moving=false,restored=false;

    template<class Front> bool accepts(const Front &f) const {
        PXIeTomicEdgeChoice choice{};
        return !routed && !polls && !f.tag && f.gateSource() && !f.internalStep() &&
            pxieTomicEdgeChoice(PXIeDuoGateChoice(f.paired),&choice) &&
            f.channel==choice.input && f.rising==bool(choice.rising);
    }
    template<class Capture> bool inspect(Capture &c) {
        static_assert(Capture::rate==2500);
        namespace cmp=analog::comparator;
        uint32_t v=0;
        return c.get(cmp::input,before) && cmp::coldStatus(before) &&
            c.get(0x20e00,v) && v==PXIeClockControl;
    }
    template<class Capture> bool start(Capture &c,PXIeRingControl *control) {
        namespace cmp=analog::comparator;
        using record::Error;
        uint32_t v=0;
        routed=true;
        if (!c.put(cmp::input,cmp::localBase) || !c.put(cmp::input,cmp::localCommand)) return false;
        clock=true;
        if (!c.put(0x20e00,analog::analogClock) || !c.get(0x20e00,v) || v!=analog::analogClock ||
            !c.get(cmp::input,selected) || !cmp::standaloneSelected(before,selected))
            return c.r.fail(Error::mode);
        const auto begin=c.timer.nowUS();
        if (PXIeRingStopping(control) || !c.arm()) return false;
        // Require a quiet baseline before accepting motion. Fail closed if
        // the edge arrives before the first coherent observation.
        for (;polls<400;) {
            if (PXIeRingStopping(control) || c.timer.nowUS()-begin>=limitUS) break;
            uint32_t state=0,status=0;
            uint64_t raw=0,done=0;
            if (!c.put(0x20184,0x28) || !c.get(0x201a0,state) ||
                (state!=10 && !c.put(0x20184,8)) || !c.counts(raw,done) ||
                !c.get(0x201f8,status)) return false;
            ++polls;
            if (done || !cmp::statusOK(status)) return c.r.fail(Error::status);
            if (raw<cursor || (raw&63) || raw>=PXIeRingStride) return c.r.fail(Error::count);
            cursor=raw;
            if (c.timer.nowUS()-begin>=limitUS || PXIeRingStopping(control)) break;
            if (state==2 && !raw && waiting+1==polls) ++waiting;
            else if (!waiting || (state!=3 && state!=5)) return c.r.fail(Error::state);
            else if (state==5) {
                if (!raw) return c.r.fail(Error::count);
                moving=true;
                return true;
            }
            const auto t=c.timer.nowUS();
            c.timer.delayUS(100);
            if (c.timer.nowUS()-t<100) break;
        }
        return c.r.fail(Error::timeout);
    }
    template<class Capture> bool restore(Capture &c) {
        namespace cmp=analog::comparator;
        if (!routed) return true;
        if (!(c.r.flags&record::idle) || c.lost) return false;
        uint32_t v=0;
        restored=(!clock || c.put(0x20e00,PXIeClockControl)) &&
            c.put(cmp::input,cmp::localRelease) && c.put(cmp::input,0x4000) &&
            c.get(0x20e00,v) && v==PXIeClockControl && c.get(cmp::input,after) &&
            cmp::localReleased(before,selected,after);
        return restored;
    }
    bool valid() const {return moving && restored && waiting && waiting<polls && polls<=400;}
    unsigned writes() const {return 6+3*polls;}
    unsigned reads() const {return 6+6*polls;}
};
}
