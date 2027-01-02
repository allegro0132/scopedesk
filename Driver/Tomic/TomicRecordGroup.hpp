#pragma once
#include "TomicLiveRef.hpp"
#include "TomicProbePulse.hpp"

// One finite Multi-Record arm. Readiness permits the disarmed source to
// export its actual hardware REF. The host never supplies a pulse, address,
// clock setting, register value or DMA length. Times are on the Mac clock.
namespace topaz::analog::multi {
struct RecordGroup {
    using Route=liveRef::BusInput;
    using Pin=stream::ProbePulse;
    PXIeRecordGroupStamp *stamp=nullptr;
    const PXIeLiveRefControl *control=nullptr;
    const PXIeRecordRingControl *host=nullptr;
    bool routed=false,driven=false,fixture=false,pin=false,counter=false;
    bool tx() const {return stamp && stamp->role==PXIeLiveBusSource;}
    bool rx() const {return stamp && stamp->role==PXIeLiveBusListener;}

    static bool accepts(const liveRef::Choice &choice,const PXIeLiveRefControl *mailbox,
                        const PXIeRecordRingControl *h,uint32_t total,bool allowProbe=false) {
        if (!mailbox || !h) return false;
        const auto mode=PXIeRecordGroupLoad(&h->group);
        const auto test=PXIeRecordGroupLoad(&h->fixture);
        if (allowProbe!=(test==PXIeRecordGroupProbe)) return false;
        if (PXIeRecordGroupLoad(&h->testReady) || PXIeLiveBusPrepared(mailbox) ||
            PXIeLiveBusClosed(mailbox) || PXIeLiveWantsPairedReads(mailbox) ||
            PXIeLiveReadPermit(mailbox)) return false;
        const auto role=pxieLiveBusRole(choice.io);
        if (role==PXIeLiveBusSource) {
            if (!choice.groupInput() || PXIeLiveBusPermit(mailbox)!=choice.ordinal ||
                !PXIeLiveBusPeerOrdinal(mailbox) || !PXIeLiveBusPeerTime(mailbox)) return false;
        } else if (PXIeLiveBusPermit(mailbox) || PXIeLiveBusPeerOrdinal(mailbox) || PXIeLiveBusPeerTime(mailbox)) return false;
        if (!choice.groupInput()) return !mode && !test;
        return mode==PXIeRecordGroupProtocol && total && total<=2 &&
            PXIeRecordGroupLoad(&h->policy)==PXIeRecordRingFill && PXIeRecordGroupLoad(&h->limit)==total &&
            (!test || (test==PXIeRecordGroupProbe && role==PXIeLiveBusListener));
    }
    void init(const liveRef::Choice &choice,PXIeRecordRingHeader &h,
              const PXIeLiveRefControl *page,const PXIeRecordRingControl *request,uint32_t ticks,bool allowProbe) {
        if (!choice.groupInput()) return;
        control=page;
        host=request;
        stamp=&h.group;
        stamp->version=PXIeRecordGroupProtocol;
        stamp->role=pxieLiveBusRole(choice.io);
        stamp->ordinal=choice.ordinal;
        stamp->io=choice.io;
        stamp->holdoffTicks=ticks;
        // Take the immutable admission result, never a second output request
        // from the writable page after the start of a normal acquisition.
        fixture=rx() && allowProbe;
    }
    bool ticket(uint64_t now) const {
        return stamp->peerOrdinal && stamp->peerReadyUS && now>=stamp->peerReadyUS &&
            now-stamp->peerReadyUS<PXIeLiveBusLeadUS &&
            PXIeLiveBusPermit(control)==stamp->ordinal && !PXIeLiveBusClosed(control) &&
            PXIeLiveBusPeerOrdinal(control)==stamp->peerOrdinal && PXIeLiveBusPeerTime(control)==stamp->peerReadyUS;
    }
    template<class Receiver> bool open(Receiver &b) {
        if (!stamp || !stamp->role) return true;
        auto &e=b.e;
        auto &c=b.c;
        const auto &io=e.io;
        uint32_t line=dma::missing;
        if (!e.fixedSelection() || !b.serial.command(2) || !io.checked || io.plan.pin ||
            io.plan.event || io.plan.clockOut || io.plan.dcSlot || io.baseClock!=PXIeClockControl ||
            e.before.route || e.active.output || !c.get(trigger::tx,line) || line) return false;
        if (rx()) return io.backplane() && io.rx()==trigger::selected && !PXIeLiveBusPermit(control);
        if (!tx() || io.plan.digital || io.rx()!=analogRx) return false;
        stamp->peerOrdinal=PXIeLiveBusPeerOrdinal(control);
        stamp->peerReadyUS=PXIeLiveBusPeerTime(control);
        if (!ticket(c.timer.nowUS())) return false;
        routed=true;
        if (!c.put(trigger::rx,Route::exportRX)) return false;
        const auto now=c.timer.nowUS();
        if (!ticket(now)) return false;
        driven=true;
        stamp->enabledUS=now;
        return c.put(trigger::tx,Route::enable) && c.get(trigger::tx,stamp->enableRead) &&
            (!stamp->enableRead || stamp->enableRead==Route::enable);
    }
    bool armed(uint64_t at) {
        if (!stamp) return true;
        if (!at || stamp->armed || (tx() && (!driven || stamp->enabledUS>at || !ticket(at)))) return false;
        stamp->armedUS=at;
        PXIeRecordGroupPublish(&stamp->armed,stamp->ordinal);
        return true;
    }
    // No listener-ready grant while the pretrigger memory is filling.
    template<class C> bool observe(C &c,uint32_t state,unsigned load) {
        if (!rx() || stamp->ready || state==3) return true;
        uint32_t line=dma::missing,status=0;
        uint64_t bytes=0,n=0;
        if (state!=5 || !c.counts(bytes,n) || n || bytes<64 || bytes%8 || bytes>=uint64_t(1)<<56 ||
            !c.get(trigger::tx,line) || line || !c.get(0x201f8,status) ||
            !record::inputMatches(status,load)) return false;
        stamp->readyUS=c.timer.nowUS();
        stamp->readyBytes=bytes;
        if (stamp->readyUS<stamp->armedUS) return false;
        PXIeRecordGroupPublish(&stamp->ready,stamp->ordinal);
        return true;
    }

    // Explicit CLI loopback only. The same fixed 1 kHz compensation
    // source as the passive test, on an already high-Z listener. The
    // counter is stopped before any neutral arm or front-end release.
    template<class C> bool pins(C &c,bool on) {
        uint32_t t=dma::missing,a=dma::missing,b=dma::missing,clock=0;
        return c.get(trigger::tx,t) && !t && c.get(0x20a30,a) && !a &&
            c.get(Pin::pin,b) && (!b || (on && b==Pin::drive)) &&
            c.get(0x20e00,clock) && clock==PXIeClockControl;
    }
    template<class C> bool silence(C &c) {
        if (!pin) return true;
        if (c.lost) return false;
        bool quiet=!counter || c.put(Pin::counter,1);
        if (!c.lost) quiet=c.put(Pin::pin,Pin::select) && quiet;
        if (!c.lost) quiet=c.put(Pin::pin,0) && quiet;
        if (!quiet || c.lost || !pins(c,false) || !pins(c,false)) return false;
        pin=counter=false;
        stamp->testOffUS=c.timer.nowUS();
        stamp->testChecks=2;
        return !stamp->testOnUS || (stamp->testOffUS>=stamp->testOnUS &&
            stamp->testOffUS-stamp->testOnUS<=PXIeRecordGroupProbeUS+100000u);
    }
    template<class C> bool poll(C &c,uint32_t completed,uint32_t total) {
        if (!rx()) return true;
        if (completed && !stamp->ready) return false;
        if (!fixture || stamp->testOffUS) return true;
        if (pin) return (completed<total && c.timer.nowUS()-stamp->testOnUS<PXIeRecordGroupProbeUS) || silence(c);
        const auto request=PXIeRecordGroupLoad(&host->testReady);
        if (!request || PXIeLiveRefCancelled(control)) return true;
        if (request!=stamp->ordinal || !stamp->ready || completed || !pins(c,false)) return false;
        pin=true;
        if (!c.put(Pin::pin,Pin::drive) || !pins(c,true)) return false;
        counter=true;
        stamp->testOnUS=c.timer.nowUS();
        return c.put(Pin::counter,2) && pins(c,true);
    }
    bool stopped(uint32_t done,uint64_t at) {
        if (!stamp) return true;
        if (stamp->stopped || !stamp->armed || at<stamp->armedUS || (rx() && done && !stamp->ready))
            return false;
        stamp->stoppedUS=at;
        stamp->count=done;
        PXIeRecordGroupPublish(&stamp->stopped,stamp->ordinal);
        return true;
    }
    // Keep the shared line driven until RX has acknowledged idle. A host
    // failure has a finite escape, always followed by physical release.
    template<class C> bool closed(C &c) {
        if (!tx()) return true;
        const auto start=c.timer.nowUS();
        for (;;) {
            const auto value=PXIeLiveBusClosed(control);
            if (value==stamp->ordinal) {stamp->peerClosed=value;return true;}
            if (value || c.timer.nowUS()-start>=PXIeRecordGroupGraceUS || c.lost ||
                !__atomic_load_n(c.online,__ATOMIC_ACQUIRE)) return false;
            c.timer.delayUS(200);
        }
    }
    template<class C> bool release(C &c) {
        bool off=silence(c);
        if (!routed) return off;
        uint32_t value=dma::missing;
        if (driven && !c.lost) off=c.put(trigger::tx,Route::disable) && off;
        if (driven && !c.lost) off=c.put(trigger::tx,0) && off;
        for (unsigned i=0;i<2 && !c.lost;++i) {
            if (c.get(trigger::tx,value) && !value) ++stamp->idleChecks;
            else off=false;
        }
        if (c.lost || !off || stamp->idleChecks!=2 || !c.put(trigger::rx,analogRx)) return false;
        stamp->releasedUS=c.timer.nowUS();
        routed=driven=false;
        return true;
    }
};
} // namespace topaz::analog::multi
