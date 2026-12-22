#pragma once
#include "CrossTrigger.hpp"
#include "CrossIndex.hpp"
#include "../../Shared/Headers/TriggerBarrier.h"
#include "../DMA/DMAEvents.hpp"

namespace topaz::cross {
// The routed event sequence has no TDC. Each board owns its counters.
// This qualification is independent of immediate-trigger RecordEvents.
inline bool routedAfter(const dma::RecordEvents &e,Index *out,uint64_t previous) {
    Index locations{};
    if (!e.deferred || !e.controllerHeld || (e.statusAtCompletion&0x100) ||
        e.previousReference!=previous || e.repeatedAnalog || e.repeatedLocal!=(previous!=0) ||
        e.zeroCreditChecks!=4 || e.preArmCredit || !e.deferredBaseline(e.preArmCount) || e.baselineChecks!=2 ||
        !e.ok() || e.observed!=64 || e.left!=24 || e.tags!=0x9c || e.changed!=8 ||
        !locations.parse(e.events,e.changed)) return false;
    if (previous && (locations.slots[0].start<=previous ||
        locations.slots[0].start-previous<PXIeCrossPostTicks)) return false;
    if (out) *out=locations;
    return true;
}

inline bool routed(const dma::RecordEvents &e,Index *out=nullptr) {
    return routedAfter(e,out,0);
}


// A slot number selects a record, never an address. Derive both
// coordinates again from the sealed event cells before any BAR access.
inline bool waveformPositions(const Evidence &e,const dma::RecordEvents &s,
                              bool sender,uint32_t (&seek)[PXIeRecordSegments]) {
    Index locations{};
    if (e.source!=sender || !e.ready || !e.valid() || !e.timed || !e.masterRequested ||
        e.masterReleased<e.masterStart || e.masterReleased>e.finishedAt ||
        e.masterStart<e.slots[1].left || e.masterReleased-e.masterStart<s.bus.masterUS ||
        e.control.raw || e.control.afterRaw || e.control.records!=2 || e.control.afterRecords!=2 ||
        !routed(s,&locations)) return false;
    if (sender) {
        if (e.barrierOpen || e.barrierConfirmed || e.barrierPolls || e.outputOff>e.masterStart) return false;
    } else if (!e.barrierPolls || e.barrierPolls>PXIeBarrierMaxPolls ||
               e.barrierOpen<e.slots[1].left || e.barrierConfirmed<e.barrierOpen ||
               e.barrierConfirmed-e.barrierOpen>=PXIeBarrierLimitUS ||
               e.barrierConfirmed>e.masterStart) return false;
    for (unsigned i=0;i<PXIeRecordSegments;++i) {
        const auto &w=locations.slots[i];
        const auto raw=e.slots[i].raw;
        if (raw>=w.stop*64 || raw-64>uint64_t(w.first+PXIeRecordPoints/2)*8) return false;
        seek[i]=w.seek;
    }
    return true;
}

// No event descriptor, stream credit or master request during either
// reference wait. Reuse the v77 completion sequence after the second edge.
template<bool Source,class PCI,class Timer,class Notify,bool longReceiver=false>
struct EventTransfer final : dma::RecordEvents {
    static_assert(!longReceiver || !Source);
    Burst<Source,PCI,Timer> &b;
    Notify &announce;
    Barrier *barrier=nullptr;
    bool entered=false,cleaned=false;

    EventTransfer(Burst<Source,PCI,Timer> &burst,Notify &notify) : b(burst),announce(notify) {
        deferred=true;
    }
    template<class IO>
    bool configure(IO &io) {
        auto &r=b.r;
        if (entered || !b.e.attempted || !r.attempted || r.finished || !io.command(2) ||
            !inspect(io)) return false;
        entered=true;
        const bool ready=b.selectInput() && r.oldEvent==eventOld && r.oldControl==timingOld &&
            io.command(2) && prepareStream(io) && queueEarly(io);
        hostBeginUS=io.timer.nowUS();
        const bool observed=ready && b.startCapture() && b.template observe<longReceiver>(announce,true);
        b.release();
        if (!observed || r.error!=Error::none || !(r.flags&record::complete) || r.state!=10 ||
            !io.command(2) || !b.observeCounts() || r.raw || r.records!=2 ||
            !confirmComplete(io)) return r.fail(Error::count);
        if (barrier) {
            // Wait with zero credit and no descriptor installed. Only the
            // issuing connection can answer this single registered wait.
            const bool granted=barrier->wait(b.e.slots[0].first,io.timer,[&] {
                return io.backend.online() && b.c.available() && io.command(2);
            });
            b.e.barrierOpen=barrier->opened;
            b.e.barrierConfirmed=barrier->confirmed;
            b.e.barrierPolls=barrier->polls;
            if (!granted) return r.fail(Error::timeout);
            uint32_t leftNow=0,mode=0,busMode=0,op=0;
            uint64_t count=0;
            if (!io.command(2) || !io.get(remaining,leftNow) || leftNow ||
                !io.get(stream,mode) || (mode&transferMask)!=running ||
                !io.get(0xa4,busMode) || busMode!=dma::link::originalMode ||
                !io.get(0x2258,op) || (op&3)!=2 || !io.readAddress(0x22a0,count) || count!=preArmCount ||
                !route.check(io)) return r.fail(Error::unsafe);
        }
        return true;
    }
    template<class IO>
    bool transfer(IO &io) {
        b.e.masterStart=io.masterStart;
        if (!entered || !controllerHeld || zeroCreditChecks!=4 || baselineChecks!=2 ||
            preArmCredit || !b.c.pending || !(b.r.flags&record::complete) ||
            b.r.flags&record::stopped || !io.command(6) || !grant(io) || !collect(io)) return false;
        hostEndUS=io.timer.nowUS();
        return true;
    }
    template<class IO>
    bool restore(IO &io) {
        if (!io.command(2)) return false;
        if (bus.flags&dma::link::disabled) b.e.masterReleased=io.timer.nowUS();
        if (entered && !cleaned) {
            b.restoreInput(controllerHeld);
            cleaned=true;
        }
        if (b.c.lost || !io.backend.online()) return false;
        return dma::RecordEvents::restore(io);
    }
    template<class Backend>
    void run(bool valid,Backend &backend,uint64_t peer=0) {
        auto &e=b.e;
        auto &r=b.r;
        if (e.attempted || !r.begin() || !begin()) return;
        e.attempted=true;
        e.source=Source;
        e.timed=true;
        e.peerWait=peer;
        b.c.start=e.epoch=b.c.timer.nowUS();
        valid=valid && (!longReceiver || barrier) && (!barrier || (!Source && barrier->fresh())) && (Source ? peer && e.epoch>=peer && e.epoch-peer<100000 : !peer);
        dma::link::Test test(b.c.pci,b.c.bar,b.c.timer,backend,bus,this);
        test.run(valid);
        e.masterRequested=(bus.flags&dma::link::requested)!=0;
        if (!entered || !cleaned || !(r.flags&record::counted)) r.fail(Error::context);
        if (bus.flags&dma::link::restored) r.flags|=record::restored;
        else r.fail(Error::restore);
        r.finished=true;
        r.stage=Stage::final;
        e.finishedAt=b.c.timer.nowUS();
        const auto elapsed=e.finishedAt-b.c.start;
        r.elapsed=elapsed>UINT32_MAX ? UINT32_MAX : uint32_t(elapsed);
        e.ready=e.valid() && e.masterRequested && e.masterStart>=e.slots[1].left &&
            e.masterReleased>=e.masterStart && e.masterReleased<=e.finishedAt &&
            e.masterReleased-e.masterStart>=bus.masterUS && (!Source || e.masterStart>=e.outputOff);
        if (!e.ready) r.fail(Error::context);
    }
};
} // namespace topaz::cross

