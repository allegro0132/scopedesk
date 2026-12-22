#pragma once
#include "TomicFullEdge.hpp"
#include "TomicPairIndex.hpp"
#include "../Trigger/CrossEvents.hpp"

// Only an authenticated joint session uses these roles. The ordinary
// EdgeTransfer instantiates LocalReference and cannot enable a transmitter.
namespace topaz::analog::coupled {
constexpr uint32_t routedRX=0x640148;
constexpr unsigned handoffUS=32000;
static_assert((routedRX & analogRx)==analogRx && cross::enabled==0x2322 &&
              cross::disabled==0x2022 && cross::activeMux==analogMux);

struct Handoff {
    static constexpr bool paired=true;
    uint64_t masterOn=0,masterOff=0;
    cross::Barrier armed{}, returned{};
    uint64_t requested=0, released=0, start=0, end=0;
    uint32_t enableRead=dma::missing, offRead=dma::missing;
    bool selected=false,drive=false,off=false,restored=false;

    bool fresh() const {
        return !masterOn && !masterOff && !start && !end && !requested && !released && !drive && !selected &&
            armed.fresh() && returned.fresh() && armed.page!=returned.page;
    }
    bool valid() const { return timed<350000>(); }
    template<unsigned limit> bool timed() const {
        static_assert(limit==350000 || limit==PXIeBurstArmLimitUS+handoffUS ||
                      limit==PXIeBurstArmLimitUS+4*PXIeBurstExtraUS+handoffUS ||
                      limit==PXIeBurstArmLimitUS+12*PXIeBurstExtraUS+handoffUS);
        return start && start<=armed.opened && armed.opened<=armed.confirmed &&
            armed.confirmed-armed.opened<handoffUS && armed.confirmed<=requested && requested<released &&
            released<=returned.opened && returned.opened<=returned.confirmed &&
            returned.confirmed-returned.opened<handoffUS &&
            returned.confirmed<=end && end-start<limit && selected && drive && off && restored &&
            (enableRead==0 || enableRead==cross::enabled) && !offRead;
    }
    template<class Detector>
    bool wait(Detector &d,cross::Barrier &stage,uint64_t *issued=nullptr) {
        const auto ticket=d.c.timer.nowUS();
        if (issued) *issued=ticket;
        return stage.wait(ticket,d.c.timer,[&] {
            return d.c.available() && d.serial.command(2) && d.c.timer.nowUS()-ticket<handoffUS;
        }) && stage.confirmed>=ticket && stage.confirmed-ticket<handoffUS;
    }
    template<class Detector>
    bool connect(Detector &d) {
        auto &c=d.c;
        if (!d.armAndCheckOther() || !wait(d,armed) || !returned.fresh() ||
            d.e.point[2].done || !d.serial.command(2)) return false;
        uint32_t value=dma::missing;
        if (!c.get(trigger::tx,value) || value) return d.r.fail(Error::mode);
        // Both references must be waiting before enabling the single
        // backplane transmitter. There is no software reference pulse.
        requested=c.timer.nowUS();
        if (!c.put(trigger::tx,cross::enabled)) return false;
        drive=true;
        if (!c.get(trigger::tx,enableRead) || (enableRead && enableRead!=cross::enabled))
            return d.r.fail(Error::mode);
        return d.selectedEdges();
    }
    template<class Detector>
    bool remove(Detector &d) {
        auto &c=d.c;
        if (!selected || c.lost || c.cleaning || !d.serial.command(2)) return false;
        c.cleaning=true;
        c.cleanupStart=c.timer.nowUS();
        // Never copy a live readback into a route command. Deassert and
        // clear the output before restoring the already active analog RX.
        off=(!drive || (c.put(trigger::tx,cross::disabled) && c.put(trigger::tx,0))) &&
            c.get(trigger::tx,offRead) && !offRead;
        if (off) {
            released=c.timer.nowUS();
            restored=c.put(trigger::rx,analogRx);
        }
        c.cleaning=false;
        return off && restored;
    }
    template<class Detector>
    bool observe(Detector &d) {
        static_assert(Detector::fast);
        auto &e=d.e;
        auto &c=d.c;
        PXIeTomicEdgeChoice x{};
        if (!fresh() || e.stage!=3 || !pxieTomicEdgeChoice(e.selection,&x) ||
            x.input!=e.channel || x.rising!=e.rising ||
            !e.profile.word() || d.r.rearmed || e.previousReceiver ||
            !e.before.safe() || e.before.route || e.active.output || !d.serial.command(2))
            return d.r.fail(Error::context);
        start=c.timer.nowUS();
        if (!c.put(trigger::rx,routedRX)) return false;
        selected=true;
        const bool complete=connect(d);
        if (!remove(d)) return d.r.fail(Error::restore);
        // B cannot obtain credit before A has stopped driving. Its signed
        // owner acknowledges only after B has returned a valid receipt and
        // released the DMA link. A has no descriptor installed during waits.
        if (!complete || d.r.error!=Error::none || !wait(d,returned)) return d.r.fail(Error::context);
        end=c.timer.nowUS();
        return valid() || d.r.fail(Error::timeout);
    }
};

template<class PCI,class Timer>
using Source=EdgeTransfer<PCI,Timer,record::Layout::shared,Handoff>;
template<class PCI,class Timer,class Notify>
using Sink=cross::EventTransfer<false,PCI,Timer,Notify,true>;

inline bool validateReceiver(const cross::Evidence &b,const dma::RecordEvents &s,
                             fullRate::Receiver &receiver) {
    fullRate::Receiver plan{};
    if (!b.ready || !b.valid() || b.source || !b.timed || !b.masterRequested ||
        !b.barrierPolls || b.barrierPolls>PXIeBarrierMaxPolls ||
        b.barrierOpen<b.slots[1].left || b.barrierConfirmed<b.barrierOpen ||
        b.barrierConfirmed-b.barrierOpen>=PXIeBarrierLimitUS || b.barrierConfirmed>b.masterStart ||
        b.masterReleased<b.masterStart || b.masterReleased>b.finishedAt ||
        b.masterReleased-b.masterStart<s.bus.masterUS ||
        b.control.raw || b.control.afterRaw || b.control.records!=2 || b.control.afterRecords!=2 ||
        !s.deferred || !s.controllerHeld || s.statusAtCompletion!=0xc03 ||
        s.previousReference || s.zeroCreditChecks!=4 || s.preArmCredit ||
        s.preArmCount>dma::Stamp::limit || (s.preArmCount&7) || s.baselineChecks!=2 ||
        !s.ok() || s.observed!=64 || s.left!=24 || s.tags!=0x9c || s.changed!=8 ||
        !plan.parse(s.events,s.changed)) return false;
    for (unsigned i=0;i<2;++i) {
        const auto &r=plan.slots.record[i];
        const uint64_t cursor=b.slots[i].raw;
        if (cursor<64 || cursor%8 || cursor>=r.written || cursor-64>(r.reference-r.start)*64)
            return false;
    }
    receiver=plan;
    return true;
}
} // namespace topaz::analog::coupled
