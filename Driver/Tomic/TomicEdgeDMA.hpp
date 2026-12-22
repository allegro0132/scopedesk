#pragma once
#include "TomicEdge.hpp"
#include "TomicEdgeIndex.hpp"
#include "../DMA/DMAEvents.hpp"
#include "../DMA/DMAWave.hpp"

namespace topaz::analog {
// Exactly one pair of completed records and two independent counter
// latches. The memory controller never wraps during the fixed test.
inline bool edgeWindows(const Edge &e,const dma::RecordEvents &s,FullTrigger request,EdgeIndex &index) {
    EdgeIndex result{};
    if (!e.ok() || !request.key || e.selection!=request.key ||
        !s.deferred || !s.controllerHeld || s.statusAtCompletion!=0xc03 ||
        !s.recordReady() || s.preArmCredit || s.hostEndUS<s.hostBeginUS ||
        s.observed!=80 || s.left!=8 || s.tags!=0xbc ||
        !result.parse(s.events,s.changed,e.bounds) ||
        !result.slots[0].covers(e.point[2].raw) ||
        !result.slots[1].covers(e.point[checkpoints-2].raw)) return false;
    index=result;
    return true;
}

struct LocalReference {
    static constexpr bool paired=false;
    template<class Detector> bool observe(Detector &b) { return b.observeReferences(); }
};

// One command prepares the front end, arms with no credit and reads
// the two sets of events. A subsequent command may select a slot only.
template<class PCI,class Timer,record::Layout L=record::Layout::ring,class Source=LocalReference>
struct EdgeTransfer final : dma::RecordEvents {
    static_assert(L==record::Layout::ring || L==record::Layout::shared);
    using Observer=Detect<PCI,Timer,L>;
    static_assert(Observer::Capture::slotSpan==EdgeWindow::span &&
                  dma::CrossWave::slotSpan==EdgeWindow::span);
    Observer &b;
    Source reference{};
    bool entered=false,cleaned=false;
    explicit EdgeTransfer(Observer &detect) : b(detect) { deferred=true; }
    template<class IO>
    bool configure(IO &io) {
        auto &r=b.r;
        if (entered || !r.attempted || r.finished || !io.command(2) || !inspect(io)) return false;
        entered=true;
        if (!b.prepare() || r.oldEvent!=eventOld || r.oldControl!=timingOld ||
            !io.command(2) || !prepareStream(io) || !queueEarly(io)) return false;
        hostBeginUS=io.timer.nowUS();
        if (!reference.observe(b) || r.error!=Error::none || !(r.flags&record::complete) ||
            r.state!=10 || !b.c.pending || r.raw || r.records!=2 || b.e.point[checkpoints-1].status!=0xc03 ||
            !io.command(2) || !confirmComplete(io) || statusAtCompletion!=0xc03 ||
            !b.serial.identity(analogClock)) return r.fail(Error::count);
        return true;
    }
    template<class IO>
    bool transfer(IO &io) {
        if constexpr (Source::paired) reference.masterOn=io.masterStart;
        if (!entered || !controllerHeld || zeroCreditChecks!=4 || baselineChecks!=2 ||
            preArmCredit || !b.c.pending || !(b.r.flags&record::complete) ||
            b.r.flags&record::stopped || !io.command(6) || !grant(io) || !collect(io)) return false;
        hostEndUS=io.timer.nowUS();
        return true;
    }
    template<class IO>
    bool restore(IO &io) {
        // A missing event-latch read goes through the link reader and
        // therefore does not set Capture::lost. Inhibit all analog writes
        // on either transport's first disconnect indication.
        if (!io.command(2) || !io.backend.online() || b.c.lost ||
            bus.fault==dma::link::Fault::disconnect) return false;
        if constexpr (Source::paired) {
            if (bus.flags&dma::link::disabled) reference.masterOff=io.timer.nowUS();
        }
        if (entered && !cleaned) {
            cleaned=true;
            if (controllerHeld && b.c.finishCapture()) b.e.stage=9;
            if (!b.c.lost && io.command(2)) b.e.returned=b.restore();
            if (!b.e.returned) b.r.fail(Error::cleanup);
        }
        if (b.c.lost || !io.backend.online()) return false;
        return dma::RecordEvents::restore(io);
    }
    template<class Backend>
    void run(const calibration::Result *cal,const Sweep *sweep,FullTrigger request,Backend &backend) {
        start(cal,sweep,request,backend);
    }
private:
    bool configure(const calibration::Result &cal,FullTrigger request,uint32_t presetKey) {
        auto &e=b.e;
        PXIeTomicEdgeChoice choice{};
        if (!request.decode(choice)) return false;
        e.channel=choice.input;
        e.rising=choice.rising;
        if (!e.profile.resolve(cal,e.rising,presetKey) || !e.planReverse(cal)) return false;
        // Decimation changes the FPGA timebase and packing. The comparator
        // is upstream of it and uses the same bounded plan as full rate.
        PXIeTomicPlan p{};
        if (!pxieTomicEdgePlanForRange(cal.image,sizeof cal.image,request.key,e.profile.filterMHz(),e.profile.rangeMV,&p) ||
            e.profile.bias[e.channel][center]!=p.offsetDAC) return false;
        e.selection=uint32_t(request.key);
        e.profile.low[e.channel]=p.lowDAC;
        e.profile.high[e.channel]=p.highDAC;
        return true;
    }
    template<class Backend>
    void start(const calibration::Result *cal,const Sweep *sweep,FullTrigger request,Backend &backend) {
        auto &e=b.e;
        auto &r=b.r;
        if (!r.begin() || !begin()) return;
        const bool valid=cal && sweep && sweep->ok() && configure(*cal,request,sweep->profile.key()) &&
                         e.profile.sameInputs(sweep->profile) &&
                         pxieTomicTDC(cal->image,sizeof cal->image,&e.bounds) &&
                         (!Observer::fast || (e.bounds.minCode>=60 && e.bounds.maxCode<=200)) &&
                         b.c.online &&
                         __atomic_load_n(b.c.online,__ATOMIC_ACQUIRE);
        b.c.start=b.c.timer.nowUS();
        dma::link::Test test(b.c.pci,b.c.bar,b.c.timer,backend,bus,this);
        test.run(valid);
        if (!entered || !cleaned || !(r.flags&record::counted)) r.fail(Error::context);
        if (bus.flags&dma::link::restored) r.flags|=record::restored;
        else r.fail(Error::restore);
        r.finished=true;
        r.stage=record::Stage::final;
        const auto elapsed=b.c.timer.nowUS()-b.c.start;
        r.elapsed=elapsed>UINT32_MAX ? UINT32_MAX : uint32_t(elapsed);
        e.serialWrites=b.serial.writes;
        e.commands=b.serial.commands;
        e.waitUS=b.serial.spent;
        if (r.error==Error::none) {
            e.stage=10;
            if (!e.ok()) r.fail(Error::context);
        }
    }
};
} // namespace topaz::analog

namespace topaz::analog {
// Captured in the FPGA's divide-by-1250 path. Positions 0/2 and 1/3
// responded separately in v64/v65. Never borrow FIFO or full-rate order.
struct EdgeShape {
    static constexpr int plateau=256;
    int before[4]{},after[4]{};
    static int code(uint64_t word,unsigned k) {
        return int(((word>>(16*k+6))&1023)^512)-512;
    }
    bool compute(const dma::CrossWave &w,const EdgeWindow &pos,unsigned input,bool rising) {
        if (input>1 || !w.qualified() || w.seek!=pos.seek || pos.first<pos.seek/8 ||
            pos.first-pos.seek/8>=16) return false;
        const unsigned skip=pos.first-pos.seek/8;
        EdgeShape s{};
        for (unsigned j=0;j<PXIeRecordPoints;++j) {
            for (unsigned k=0;k<4;++k) {
                const int x=code(w.payload[j+skip],k);
                if (x<=-512 || x>=511) return false;
                if (j>=128 && j<128+plateau) s.before[k]+=x;
                if (j>=1664 && j<1664+plateau) s.after[k]+=x;
            }
        }
        for (unsigned k=0;k<4;++k) {
            const int step=(rising?1:-1)*(s.after[k]-s.before[k]);
            if (k%2==input) {
                if (step<64*plateau || step>576*plateau) return false;
                const int other=(rising?1:-1)*(s.after[k^2]-s.before[k^2]);
                if (step-other < -32*plateau || step-other > 32*plateau) return false;
                // Require the bulk of the step inside the center 512 groups.
                int left=0,right=0;
                for (unsigned j=0;j<64;++j) {
                    left+=code(w.payload[skip+704+j],k);
                    right+=code(w.payload[skip+1280+j],k);
                }
                if ((rising?1:-1)*(right-left)*8<step) return false;
            } else if (step < -12*plateau || step > 12*plateau) return false;
        }
        *this=s;
        return true;
    }
};

// The two waves are read-only after their first transfer. The caller has
// no address, offset, grant, or record-count argument.
struct EdgeRecords {
    dma::RecordEvents timing;
    dma::CrossWave wave[2];
    unsigned closed=0;
    bool complete=false;
    bool passed(const Edge &e,FullTrigger request) const {
        EdgeIndex index;
        if (!complete || closed!=2 || !edgeWindows(e,timing,request,index)) return false;
        for (unsigned i=0;i<2;++i) {
            EdgeShape shape{};
            if (wave[i].slot!=i || !shape.compute(wave[i],index.slots[i],e.channel,e.rising)) return false;
        }
        return true;
    }

    template<class PCI,class Timer,class Backend,class GetBackend,class Release>
    void acquire(Detect<PCI,Timer,record::Layout::ring> &b,const calibration::Result *cal,const Sweep *sweep,
                 FullTrigger request,Backend &backend,GetBackend get,Release release) {
        if (complete || timing.bus.attempted || b.r.attempted) return;
        auto &e=b.e;
        EdgeTransfer<PCI,Timer> transfer(b);
        transfer.run(cal,sweep,request,backend);
        timing=transfer;
        release(&backend,timing.bus);
        EdgeIndex index;
        if (!edgeWindows(e,timing,request,index)) return;
        for (unsigned n=0;n<2;++n) {
            auto &w=wave[n];
            w.slot=n;
            w.seek=index.slots[n].seek;
            if (!b.c.available() || !b.serial.command(0) || !w.begin()) return;
            auto *pool=get();
            if (!pool) { w.bus.fail(dma::link::Fault::context); w.bus.finished=true; return; }
            dma::link::Test readout(b.c.pci,b.c.bar,b.c.timer,*pool,w.bus,&w);
            readout.run(pool->online());
            release(pool,w.bus);
            EdgeShape shape{};
            if (!shape.compute(w,index.slots[n],e.channel,e.rising)) return;
            ++closed;
        }
        complete=true;
    }
};
} // namespace topaz::analog
