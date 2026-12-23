#pragma once
#include <stdint.h>
#include "TomicProbePulse.hpp"

namespace topaz::analog::jointBurst {

// A single physical source drives both probe tips. The receiver has no
// path to the counter or the PFI crosspoint. Each output interval
// covers one 30 ms bias step and ends before any event or waveform DMA.
struct PulseClock {
    using Pin=topaz::stream::ProbePulse;
    static constexpr uint32_t lead=PXIePulseSettleUS, limit=PXIePulseMaxUS;
    static_assert(lead>=2000 && lead+30000<limit && limit<65536);
    bool requested=false,routed=false,started=false,stopped=false,released=false,restored=false;
    uint32_t gates[4]{},echo=0,completed=0,writes=0,checks=0;
    bool sealed() const {
        if (!requested) return !completed && !writes && !checks && !routed && !started;
        return completed==4 && writes==20 && checks==24 && routed && started && stopped && released && restored;
    }
    template<class D> bool write(D &d,uint32_t at,uint32_t value) {
        if (writes>=20 || !d.c.available() || !d.serial.command(2) || !d.c.put(at,value)) return false;
        ++writes;
        return true;
    }
    template<class D> bool pins(D &d,bool on,bool first=false) {
        uint32_t status=0,tx=0,unused=0,pin=0;
        auto &c=d.c;
        if (!c.available() || !d.serial.command(2) || !c.get(0x201f8,status) || !record::inputMatches(status,0) ||
            !c.get(0x20a10,tx) || (tx && tx!=cross::enabled) ||
            !c.get(0x20a30,unused) || unused || !c.get(Pin::pin,pin)) return false;
        // Ohio may return zero for an active route. A changed readback
        // while the source is enabled is never accepted.
        if (on) {
            if (first) echo=pin;
            if ((pin && pin!=Pin::drive) || pin!=echo) return false;
        } else if (pin) return false;
        ++checks;
        return true;
    }
    template<class D> bool close(D &d,uint64_t &end) {
        auto &c=d.c;
        // Even on a serial timeout, reserve the controller's bounded
        // cleanup interval. Never re-enable a lost device or PCI decode.
        const bool cleaning=c.cleaning;
        const auto start=c.cleanupStart;
        if (!cleaning) {
            c.cleaning=true;
            c.cleanupStart=c.timer.nowUS();
        }
        end=c.timer.nowUS();
        if (started) stopped=write(d,Pin::counter,1);
        // Remove the output driver even if the counter did not acknowledge.
        released=write(d,Pin::pin,Pin::select);
        const bool off=write(d,Pin::pin,0);
        restored=off && pins(d,false) && pins(d,false);
        c.cleaning=cleaning;
        c.cleanupStart=start;
        return stopped && released && restored;
    }
    template<class D> bool event(D &d,unsigned i,uint32_t previous) {
        if (!requested) return d.bias(d.e.channel,d.e.rising);
        auto &c=d.c;
        if (i>=4 || i!=completed || (i && (!released || !restored || !stopped)) ||
            !c.pending || c.cleaning || d.e.selection!=34 || d.e.channel!=1 || !d.e.rising ||
            d.e.profile.key()!=PXIeWidePilotFront || d.e.profile.split() || d.e.profile.loadMask ||
            d.e.profile.acMask || d.r.state!=5 || d.r.error!=record::Error::none ||
            d.r.writes+32>=c.writeBudget || d.r.reads+64>=c.readBudget || !pins(d,false))
            return d.r.fail(record::Error::unsafe);
        routed=started=stopped=released=restored=false;
        if (!write(d,Pin::pin,Pin::drive)) return d.r.fail(record::Error::unsafe);
        routed=true;
        uint64_t begin=0,end=0;
        const bool crossed=[&] {
            if (!pins(d,true,true) || !write(d,Pin::counter,2)) return false;
            started=true;
            begin=c.timer.nowUS();
            if (begin<d.epoch || begin-d.epoch<previous || begin-d.epoch-previous>=65536) return false;
            c.timer.delayUS(lead);
            const auto t=c.timer.nowUS();
            if (t<begin+lead || t-begin>=10000 || !pins(d,true) || !d.bias(1,true)) return false;
            return pins(d,true);
        }();
        const bool clean=close(d,end);
        if (!clean) return d.r.fail(record::Error::restore);
        if (!crossed || end<begin+lead+30000 || end-begin>=limit)
            return d.r.fail(record::Error::timeout);
        gates[i]=uint32_t(begin-d.epoch-previous) | uint32_t(end-begin)<<16;
        ++completed;
        return true;
    }
};
} // namespace topaz::analog::jointBurst
