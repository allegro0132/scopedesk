#pragma once
#include "../../Shared/Headers/TomicLiveIO.h"

// Only the Live receiver can install a nonzero setting. There is no
// free-running pin lease. Driver enable ends before every host ACK.
namespace topaz::analog {
struct FrontIO {
    uint32_t code=0;
    PXIeLiveIOPlan plan{};
    bool touched=false, drive=false, released=false, checked=false;
    bool same(const FrontIO &saved) const {
        return code==saved.code && plan.bias==saved.plan.bias && plan.cap==saved.plan.cap &&
            plan.mux==saved.plan.mux && plan.routeRising==saved.plan.routeRising;
    }
    uint32_t clock() const {
        return (PXIeClockControl | (plan.digital ? 0u:0x100u)) & ~(plan.clockOut ? 4u:0u);
    }
    uint32_t mode(bool rising) const {
        return plan.digital ? 0x200020:((code ? plan.routeRising:rising) ? 0x20002c:0x20002e);
    }
    uint32_t edge() const {return plan.routeRising ? 0x10000u:0x20000u;}
    uint32_t rx() const {return plan.digital ? edge()|(0x110u+plan.source-2u):0x200148u;}
    bool active(uint32_t status) const {
        // The PFI front-panel receiver returned 3 on the live status
        // port. Neither a PXI_Trig0 listener nor the idle word proves it.
        return plan.digital ? status==3:status==0x46;
    }
    uint32_t address() const {return plan.pin ? 0x20a34:0x20a30;}
    uint32_t event() const {
        // MRU sources 14..17, 19..21, with no receiver side effects.
        return (plan.event>4 ? 0x50u:0x4fu)+plan.event;
    }
    template<class C> bool pins(C &c,bool on) const {
        for (unsigned i=0;i<2;++i) {
            uint32_t v=0;
            if (!c.get(0x20a30+4*i,v) || (v && (!on || i!=plan.pin || v!=(0x100u|event()))))
                return false;
        }
        return true;
    }
    template<class C> bool preflight(C &c) {
        if (!code) return true;
        if (checked || drive || released || !pins(c,false)) return false;
        checked=true;
        return true;
    }
    template<class C> bool enable(C &c) {
        if (!plan.event) return true;
        if (!checked || drive || released || !pins(c,false)) return false;
        drive=true;
        return c.put(address(),0x100u|event()) && pins(c,true);
    }
    template<class C> bool disable(C &c) {
        if (!checked) return !drive;
        bool ok=true;
        if (drive) {
            ok=c.put(address(),event());
            if (!c.lost) ok=c.put(address(),0) && ok;
        }
        released=ok && !c.lost && pins(c,false) && pins(c,false);
        return released;
    }
    bool proof() const {
        return !code || (checked && released && drive==bool(plan.event));
    }
    // Use only the verified DC high-impedance TRIG relay word. The two
    // sample inputs must already have their independent fixed DC latch.
    template<class S> bool trig(S &s,bool on) {
        if (!plan.bnc || !checked || on==touched || s.touched!=3 || s.activePreset!=1000 ||
            s.loadMask || s.dcLatch!=latch || s.uncertain) return false;
        if (on) touched=true;
        if (!s.send(0x065a1701,0x1a0000u|(on ? plan.bias:mid)) ||
            !s.send(0x060e1701,0x1a0000u|(on ? plan.cap:0u)) ||
            !(on ? s.send(0x0f4a2410,0x031f56de,4):s.condition(2,cold,0)) ||
            !s.send(0x025e0701,latch|(on ? 0x20u:0u)) || !s.delay(40650)) return false;
        if (!on) touched=false;
        return true;
    }
    template<class S,class P> bool route(S &s,const P &p,unsigned channel) const {
        if (!checked || plan.digital || channel>1 || s.touched!=3 || s.activePreset!=1000 ||
            s.loadMask || p.key()!=1000 || p.acMask || p.loadMask ||
            !plan.mux || plan.mux>3 || touched!=bool(plan.bnc)) return false;
        if (!s.send(selectCommand,normalSource+(plan.bnc?4u:1u+channel))) return false;
        for (unsigned i=0;i<2;++i) {
            const auto setting=(!plan.bnc && i==channel) ? plan.mux:1u;
            if (setting!=3) {
                if (!s.routeInput(i,p,setting)) return false;
            } else {
                const auto word=p.word(i);
                if (!word || word!=preset(1000) ||
                    !s.send(0x0f422410+(i<<18),uint32_t(word),uint32_t(word>>32)|3u)) return false;
            }
        }
        return plan.bnc ? s.send(0x0f4a2410,0x031f56de,4u|plan.mux):s.condition(2,cold,1);
    }
};
} // namespace topaz::analog
