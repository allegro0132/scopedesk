#pragma once
#include "TomicStreamFront.hpp"
#include "../../Shared/Headers/TriggerBarrier.h"

namespace topaz::analog::coupled {

// Separate CPU tickets bracket the original short trigger and DMA handoffs.
// No memory decoding, DMA descriptor or armed acquisition during these waits.
// Never accept values from the host as addresses, durations or DAC codes.
struct FrontGate {
    uint64_t opened=0,confirmed=0;
    uint32_t polls=0;
    static constexpr unsigned limit=450000;
    template<class F> bool wait(PXIeBarrier *p,F &front) {
        auto &c=front.c;
        auto idle=[&] {
            return !c.lost && __atomic_load_n(c.online,__ATOMIC_ACQUIRE) && front.serial.command(0);
        };
        if (!p || opened || confirmed || polls || !idle() || PXIeReleased(p)) return false;
        opened=c.timer.nowUS();
        uint64_t zero=0;
        if (!opened || opened==UINT64_MAX ||
            !__atomic_compare_exchange_n(&p->waiting,&zero,opened,0,__ATOMIC_RELEASE,__ATOMIC_RELAXED)) return false;
        while (polls<limit/200) {
            ++polls;
            if (!idle() || PXIeWaiting(p)!=opened) return false;
            const auto ack=PXIeReleased(p),now=c.timer.nowUS();
            if (now<opened || now-opened>=limit) return false;
            if (ack) {
                if (ack!=opened) return false;
                confirmed=now;
                return true;
            }
            c.timer.delayUS(200);
        }
        return false;
    }
};

struct ListenerFront {
    static constexpr uint32_t marker=0x5160b127;
    FrontGate before{},after{};
    uint64_t began=0,ended=0,words[16]{},heldWords[2]{};
    uint32_t preset=0,phase=0,failure=0,at=0,writes=0,checks=0;
    bool complete=false;
    uint32_t readyStatus=0,releasedStatus=0;

    template<class F> void remember(const F &f) {
        phase=f.phase;
        failure=uint32_t(f.r.error);
        at=f.r.errorAt;
        writes=f.serial.writes;
        checks=f.checks;
    }

    // Bracket the signed normal-source sequence by the same event latch as
    // the seven-frame sweep. Use separate accounting for the two mode writes.
    // The event controller must see its original latch on entry and return.
    template<class F> bool start(F &f) {
        auto &c=f.c;
        auto &s=f.serial;
        if (began || !f.ready() || !s.command(0)) return false;
        c.start=began=c.timer.nowUS();
        if (!began || !c.available()) return false;
        preset=f.key();
        record::Result mode{};
        typename F::Control gate{c.pci,c.bar,c.timer,mode,c.online};
        gate.start=began;
        bool ok=false;
        if (s.set(2) && gate.preflight() && s.identity() &&
            s.is(0x21030,0xd3) && s.is(fifo::configReg,0) &&
            gate.put(0x2024c,16)) {
            f.r.oldEvent=mode.oldEvent;
            bool applied=f.apply();
            readyStatus=f.readyStatus;
            if (applied && (f.tag || f.profile.split())) {
                for (unsigned i=0;i<2;++i) {
                    heldWords[i]=s.heldWords[i];
                    if (!heldWords[i] || heldWords[i]!=pxieTomicListenerWord(preset,PXIeStampAPI,i))
                        applied=f.r.fail(record::Error::context);
                }
            }
            if (!applied && f.r.attempted && !c.lost && !f.serial.uncertain) f.release();
            gate.cleaning=true;
            gate.cleanupStart=c.timer.nowUS();
            ok=!c.lost && !gate.lost && s.command(2) && gate.put(0x2024c,mode.oldEvent) &&
               gate.get(0x2024c,f.r.finalEvent) && f.r.finalEvent==mode.oldEvent && applied;
        }
        c.lost|=gate.lost;
        const bool closed=s.set(0);
        remember(f);
        if (!failure && mode.error!=record::Error::none) {
            failure=uint32_t(mode.error);
            at=mode.errorAt;
        }
        return ok && closed;
    }

    // Always finish the receiver's DMA and trigger cleanup first. Restoring
    // the analog path cannot be used to clear a retained DMA mapping.
    template<class F> bool finish(F &f,bool captureIdle) {
        auto &c=f.c;
        auto &s=f.serial;
        if (!began || ended || !captureIdle || c.lost || !f.prepared || f.r.finished ||
            !__atomic_load_n(c.online,__ATOMIC_ACQUIRE) || !s.command(0)) return false;
        c.cleaning=true;
        c.cleanupStart=c.timer.nowUS();
        const bool good=s.set(2) && s.identity() && s.is(0x2024c,f.r.oldEvent) &&
            s.is(0x20a10,0) && f.release() && s.is(0x2024c,f.r.oldEvent);
        releasedStatus=f.releasedStatus;
        const bool closed=s.set(0);
        ended=c.timer.nowUS();
        remember(f);
        if (!good || !closed || !f.ok() || !before.confirmed || !after.confirmed ||
            began>before.opened || before.opened-began<f.setupUS || before.opened-began>=180000 ||
            before.confirmed>after.opened || after.confirmed>ended ||
            ended-after.confirmed<f.releaseUS || ended-after.confirmed>=160000) return false;
        using dma::pair;
        words[0]=pair(preset,marker);
        words[1]=pair(f.profile.bias[0][center],f.profile.bias[1][center]);
        words[2]=pair(f.profile.cap[0],f.profile.cap[1]);
        words[3]=pair(s.commands,s.writes);
        words[4]=pair(f.armEvidence(),f.r.readyPolls);
        words[5]=pair(f.setupUS,f.releaseUS);
        words[6]=pair(s.spent,f.checks);
        words[7]=pair(f.r.oldEvent|(readyStatus<<16),f.r.finalEvent|(releasedStatus<<16));
        words[8]=began;
        words[9]=before.opened;
        words[10]=before.confirmed;
        words[11]=after.opened;
        words[12]=after.confirmed;
        words[13]=ended;
        words[14]=pair(before.polls,after.polls);
        words[15]=f.profile.word(0);
        complete=true;
        return true;
    }
};
} // namespace topaz::analog::coupled
