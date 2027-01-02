#pragma once
#include "../../Shared/Headers/TomicLiveIO.h"

// Only the Live receiver can install a nonzero setting. There is no
// free-running pin lease. Driver enable ends before every host ACK.
namespace topaz::analog {
struct FrontIO {
    uint32_t baseClock=PXIeClockControl;
    uint32_t code=0;
    PXIeLiveIOPlan plan{};
    bool touched=false, drive=false, released=false, checked=false;
    bool dcSet=false,dcReturned=false;
    bool same(const FrontIO &saved) const {
        return baseClock==saved.baseClock && code==saved.code && plan.bias==saved.plan.bias && plan.cap==saved.plan.cap &&
            plan.mux==saved.plan.mux && plan.routeRising==saved.plan.routeRising &&
            plan.dcSlot==saved.plan.dcSlot && plan.dcDAC==saved.plan.dcDAC;
    }
    bool backplane() const {return plan.source==PXIeFrontBackplane;}
    bool finePin() const {return plan.source==PXIeFrontPFI0Fine;}
    bool coarse() const {return plan.digital && !finePin();}
    bool reference() const {return plan.event==PXIeFrontReference;}
    bool routed=false,unrouted=false;
    uint32_t clock() const {
        // MRU 12 -> 43. No other PFI input is wired to the TDC.
        if (finePin()) return baseClock & ~(0x340u | (plan.clockOut ? 4u:0u));
        return (baseClock | (plan.digital ? 0u:0x100u)) & ~(plan.clockOut ? 4u:0u);
    }
    uint32_t mode(bool rising) const {
        // NI digital TDC polarity (0x27a6) is opposite to the analog
        // front end. The direct PFI route keeps selecting the edge at RX.
        if (finePin()) return plan.routeRising ? 0x20002e:0x20002c;
        return plan.digital ? 0x200020:((code ? plan.routeRising:rising) ? 0x20002c:0x20002e);
    }
    uint32_t edge() const {return plan.routeRising ? 0x10000u:0x20000u;}
    uint32_t rx() const {return backplane() ? 0x10108u:coarse() ? edge()|(0x110u+plan.source-2u):0x200148u;}
    bool active(uint32_t status) const {
        // The PFI front-panel receiver returned 3 on the live status
        // port. Neither a PXI_Trig0 listener nor the idle word proves it.
        if (backplane()) return status==0x3c077 || status==0x3c076;
        return coarse() ? status==3:status==0x46;
    }
    uint32_t address() const {return plan.pin ? 0x20a34:0x20a30;}
    uint32_t event() const {
        // MRU 14..17, 19..23 and ReferenceTrigger (40). Node 23 is
        // 0x5a, not adjacent to node 22. Only node 40 modifies RX.
        constexpr uint32_t events[]={0,0x50,0x51,0x52,0x53,0x55,0x56,0x57,0x58,0x5a,0x22};
        return plan.event<=PXIeFrontReference ? events[plan.event]:0;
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
        if (!checked || drive || released || routed || unrouted || !event() || !pins(c,false)) return false;
        if (reference()) {
            // Both routing fields must precede output enable. Only the
            // verified 37 -> 69 -> 40 receiver can be exported.
            if (coarse() || rx()!=0x200148) return false;
            routed=true;
            if (!c.put(0x20a58,0x640148)) return false;
        }
        drive=true;
        return c.put(address(),0x100u|event()) && pins(c,true);
    }
    template<class C> bool disable(C &c,bool idle=true) {
        if (!checked) return !drive;
        bool ok=true;
        if (drive) {
            ok=c.put(address(),event());
            if (!c.lost) ok=c.put(address(),0) && ok;
        }
        released=ok && !c.lost && pins(c,false) && pins(c,false);
        // Do not drop the internal route until both connector outputs
        // have been cleared. Final controller cleanup checks idle again.
        if (routed && released) {
            unrouted=idle && c.put(0x20a58,0x200148);
            released=unrouted;
        }
        return released;
    }
    bool pinsReleased() const {
        return !code || (checked && released && drive==bool(plan.event) &&
                         routed==reference() && unrouted==routed);
    }
    bool proof() const {
        return pinsReleased() && (!code || (dcSet==bool(plan.dcSlot) && dcReturned==dcSet));
    }
    unsigned dcMoves() const {return plan.dcSlot && plan.dcSlot!=3 ? 2u:0u;}
    template<class S,class P> bool parkDC(S &s,const P &p,unsigned channel,bool restore) {
        if (!plan.dcSlot) return true;
        const auto preset=pxieLiveIOPreset(code);
        if (!preset || channel>1 || !checked || released || drive || dcReturned || restore!=dcSet ||
            code!=pxieLiveDCWithBand(plan.dcSlot,pxieLiveIOBand(code)) || s.touched!=3 || s.activePreset!=preset ||
            s.loadMask || s.dcLatch!=latch || s.uncertain || p.key()!=preset || p.acMask || p.loadMask ||
            !s.command(2) || !s.identity(clock())) return false;
        const unsigned peer=1-channel;
        const auto &v=p.bias[peer];
        const uint32_t goal=plan.dcDAC;
        if (goal<v[down] || goal>v[up] || s.offsets[peer]!=(restore ? goal:v[center]) ||
            (plan.dcSlot==1 && goal!=v[down]) || (plan.dcSlot==5 && goal!=v[up]) ||
            (plan.dcSlot==2 && !(goal>v[down] && goal<v[center])) ||
            (plan.dcSlot==4 && !(goal>v[center] && goal<v[up])) ||
            (plan.dcSlot==3 && goal!=v[center])) return false;
        const auto value=restore ? v[center]:goal;
        if (dcMoves() && !s.input(peer,value,latch,1)) return false;
        if (!s.identity(clock()) || s.offsets[peer]!=value || s.capacitors[peer]!=p.cap[peer]) return false;
        (restore ? dcReturned:dcSet)=true;
        return true;
    }
    // Use only the verified DC high-impedance TRIG relay word. The two
    // sample inputs must already have their independent fixed DC latch.
    template<class S> bool trig(S &s,bool on) {
        if (!plan.bnc || !checked || on==touched || s.touched!=3 || s.activePreset!=pxieLiveIOPreset(code) ||
            s.applied!=s.loadMask || s.loadAC || s.dcLatch!=latch || s.uncertain) return false;
        if (on) touched=true;
        if (!s.send(0x065a1701,0x1a0000u|(on ? plan.bias:mid)) ||
            !s.send(0x060e1701,0x1a0000u|(on ? plan.cap:0u)) ||
            !(on ? s.send(0x0f4a2410,0x031f56de,4):s.condition(2,cold,0)) ||
            !s.send(0x025e0701,(s.loadMask ? s.loadLatch:latch)|(on ? 0x20u:0u)) || !s.delay(40650)) return false;
        if (!on) touched=false;
        return true;
    }
    template<class S,class P> bool route(S &s,const P &p,unsigned channel) const {
        if (!checked || plan.digital || channel>1 || s.touched!=3 || s.activePreset!=pxieLiveIOPreset(code) ||
            s.loadMask!=p.loadMask || p.key()!=s.activePreset || p.acMask ||
            !plan.mux || plan.mux>3 || touched!=bool(plan.bnc)) return false;
        if (!s.send(selectCommand,s.sourceBase+(plan.bnc?4u:1u+channel))) return false;
        for (unsigned i=0;i<2;++i) {
            const auto setting=(!plan.bnc && i==channel) ? plan.mux:1u;
            if (setting!=3 || p.loadMask) {
                if (!s.routeInput(i,p,setting)) return false;
            } else {
                const auto word=p.word(i);
                if (!word || word!=preset(p.key()) ||
                    !s.send(0x0f422410+(i<<18),uint32_t(word),uint32_t(word>>32)|3u)) return false;
            }
        }
        return plan.bnc ? s.send(0x0f4a2410,0x031f56de,4u|plan.mux):s.condition(2,cold,1);
    }
};
} // namespace topaz::analog
