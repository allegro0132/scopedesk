#pragma once
#include "TomicEdgeDMA.hpp"
#include "TomicFullResponse.hpp"

// Full-speed capture shares the disconnected sequence and timestamp
// grant. Only this path accepts a signed host's bounded trigger choice.
namespace topaz::analog::fullRate {
template<class PCI,class Timer>
using Transfer=EdgeTransfer<PCI,Timer,record::Layout::shared>;

// Retain relative intervals only, and only from a fully checked event
// transfer. These observations are diagnostic and never authorize reads.
struct TimingObservation {
    uint32_t pre=0,stop=0,coarseDistance=0,early=0,phase=0;
    static uint32_t delta(uint64_t a,uint64_t b) {
        return a>=b && a-b<UINT32_MAX ? uint32_t(a-b) : UINT32_MAX;
    }
    bool read(const dma::RecordEvents &s,unsigned i) {
        if (i>=2 || !s.deferred || s.observed!=80 || !s.recordReady()) return false;
        const uint64_t start=s.eventValue(2,i!=0),ref=s.eventValue(3,i!=0);
        const uint64_t tdc=s.eventValue(5,i!=0),coarse=tdc>>12;
        pre=delta(ref,start);
        stop=delta(s.eventValue(4,i!=0),0);
        early=coarse<ref;
        coarseDistance=early ? delta(ref,coarse) : delta(coarse,ref);
        phase=uint32_t(tdc>>8)&15;
        return true;
    }
};

inline bool timingOK(const FullEdge &e,const dma::RecordEvents &s,FullTrigger request) {
    if (!e.ok() || e.selection!=request.key ||
        !s.deferred || !s.controllerHeld || s.statusAtCompletion!=0xc03 ||
        !s.recordReady() || s.preArmCredit || s.hostEndUS<s.hostBeginUS ||
        s.zeroCreditChecks!=4 || s.baselineChecks!=2 ||
        s.observed!=80 || s.left!=8 || s.tags!=0xbc) return false;
    Pair p;
    if (!p.parse(s.events,s.changed,e.bounds) || e.control.rearmed!=s.afterReadout() ||
        s.repeatedAnalog!=e.control.rearmed) return false;
    if (e.control.rearmed && (p.record[0].start<=s.previousReference ||
        p.record[0].start-s.previousReference<PXIeCrossPostTicks)) return false;
    // The second slot must not open during the first posttrigger interval.
    // Tag 4 can include a final alignment increment, so use the configured
    // interval, not the aligned count, to test chronology.
    if (p.record[1].start-p.record[0].reference<PXIeCrossPostTicks) return false;
    for (unsigned i=0;i<2;++i) {
        const auto &r=p.record[i];
        const auto before=(r.reference-r.start)*64;
        // Compare cumulative, open-slot byte counters, not modulo seeks.
        // Each latch precedes the deliberate transition in the selected
        // direction. A count beyond the event means stale or mixed data.
        for (unsigned k=i*3;k<(i ? checkpoints-1:3);++k) {
            const auto position=e.point[k].raw;
            if (position%8 || position>before) return false;
        }
    }
    return true;
}

class Session {
    Reader reader{};
    FullEdge edge{};
    dma::RecordEvents timing{};
    bool attempted=false, started=false, badSignal=false;
    Response response[2]{};
public:
    const FullEdge &report() const { return edge; }
    const dma::RecordEvents &events() const { return timing; }
    bool complete() const {
        return started && !badSignal && reader.complete() &&
            response[0].valid(edge.channel,edge.rising) && response[1].valid(edge.channel,edge.rising);
    }
    Fault fault() const { return badSignal ? Fault::response : reader.fault; }
    const Response *signal(unsigned i) const { return i<2 && complete() ? &response[i]:nullptr; }
    unsigned framesRead() const { return reader.accepted; }
    unsigned transfers() const { return reader.transfers; }
    bool ready() const { return started && !badSignal && reader.active && fault()==Fault::none; }

    template<class PCI,class Timer,class Backend,class Release>
    bool acquire(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,
                 const calibration::Result *cal,const Sweep *sweep,FullTrigger request,
                 Backend &backend,Release release,uint64_t prior=0,uint32_t previousReceiver=0) {
        if (attempted) return false;
        attempted=true;
        using Run=Transfer<PCI,Timer>;
        typename Run::Observer detector(pci,bar,timer,edge,online);
        Run run(detector);
        if (prior>=(uint64_t(1)<<61) || (previousReceiver && (!prior || previousReceiver!=analogIdleRX))) {
            release(&backend,run.bus);
            return false;
        }
        edge.previousReceiver=previousReceiver;
        edge.control.rearmed=prior!=0;
        run.previousReference=prior;
        run.repeatedAnalog=prior!=0;
        run.run(cal,sweep,request,backend);
        timing=run;
        // No waveform request is possible until timestamp resources have
        // been handed back and the board command is back at its baseline.
        release(&backend,timing.bus);
        if (!timingOK(edge,timing,request) || !detector.c.available() ||
            !detector.serial.command(0)) return false;
        started=reader.begin(timing.events,timing.changed,edge.bounds,prior!=0);
        return started;
    }

    template<class Get>
    bool next(unsigned number,Frame &out,Get get) {
        if (!started || badSignal || !reader.next(number,out,get)) return false;
        const unsigned local=number%Reader::frames;
        if (!local) return true;
        Response &shape=response[out.segment];
        if (!shape.add(out) || (local==count && !shape.valid(edge.channel,edge.rising))) {
            badSignal=true;
            return false;
        }
        return true;
    }
};
} // namespace topaz::analog::fullRate
