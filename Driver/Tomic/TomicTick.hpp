#pragma once
#include "../Trigger/CrossEvents.hpp"

// One internal reference trial. No caller-selected addresses, pulse
// widths, destinations, front-panel commands or waveform transfers.
// Never copy a PCI status value into a selector or output command.
namespace topaz::tick {
using dma::pair;
using record::Error;
namespace link=dma::link;
constexpr uint32_t commandPort=0x20e20, reference=0x10130, testTone=0x10133;
enum class Receiver:uint32_t { frequency=PXIeReceiverFrequency, tone=PXIeReceiverTone };
constexpr bool validReceiver(Receiver value) {
    return value==Receiver::frequency || value==Receiver::tone;
}
static_assert(PXIeToneStart==PXIeTickEvents+1 && PXIeReceiverTone<256 && PXIeReceiverFrequency<256);
constexpr uint32_t activeUS=PXIeTickActiveUS, quietUS=PXIeTickQuietUS, pollUS=PXIeTickPollUS;
constexpr uint32_t stoppedFlags=record::success & ~(record::counted|record::complete);
constexpr uint32_t maxQuiet=6000, maxActive=activeUS+5000, maxPolls=96;
constexpr uint32_t firstPFI=0x20a30,secondPFI=0x20a34;
static_assert(PXIeCrossDivisor==1 && PXIeEventBytes==88 && PXIeStampScalars==16 &&
              PXIeStreamNormalADC==1 && PXIeStreamBias==0 && PXIeCrossStride==268435456);
struct Sample {
    uint32_t us=0, raw=0;
};
enum class Outcome:uint32_t { fresh, fault, expired, received };

struct Report {
    explicit Report(Receiver source=Receiver::frequency):receiver(source) {}
    const Receiver receiver;
    record::Result control{};
    trigger::Selection before{},active{},after{};
    Sample quiet[3]{};
    dma::RecordEvents timing{};
    uint32_t stage=0,sampled=0,checks=0,routeChecks=0,startedUS=0,stoppedUS=0;
    bool selected=false,started=false,stopped=false,deselected=false;
    Outcome outcome=Outcome::fresh;
    bool selectedInput() const {
        // v115 read 3 here, not the selector command. Only allow this
        // transition with an idle transmitter and zero mux readback.
        return before.input==2 && !before.route && !before.output &&
               !active.output && active.input==3 && !active.route;
    }
    bool restored() const {
        const auto &r=control;
        const auto &d=timing;
        const auto &b=d.bus;
        if (!validReceiver(receiver) || !r.attempted || !r.finished || r.error!=Error::none || r.code ||
            stage!=9 || sampled!=3 || checks!=4 || routeChecks!=2 || !selected || !started || !stopped ||
            !deselected || !selectedInput() || !after.restored(before) ||
            startedUS>=maxQuiet || startedUS<quiet[2].us || stoppedUS<=startedUS ||
            stoppedUS-startedUS<pollUS || stoppedUS-startedUS>=maxActive ||
            stoppedUS>r.elapsed || r.elapsed>=350000) return false;
        for (unsigned i=0;i<3;++i) {
            if (quiet[i].raw<64 || quiet[i].raw%8 || quiet[i].raw>=PXIeCrossStride ||
                (i && (quiet[i].us<quiet[i-1].us+quietUS || quiet[i].raw<=quiet[i-1].raw))) return false;
        }
        return r.initialRaw==0 && r.initialRecords==0 && !r.rearmed && r.ratio==1 &&
            r.pulses()==0 && !r.emitted && r.routeTrace==15 && r.sources==4 &&
            r.finalState==1 && r.stoppedMask==link::all && r.afterMask==link::all &&
            r.oldControl==r.finalControl && r.oldEvent==r.finalEvent &&
            (r.first==3 || r.first==5) && (r.seen&(1u<<r.first)) && (r.seen&32) && !(r.seen&~0x468u) &&
            r.polls>=4 && r.polls<=maxPolls && r.status && r.status<=0xffff && !(r.status&0x100) &&
            !d.drainError && !d.primed && d.resetPolls && (d.flags&dma::Stamp::resetOK) &&
            (d.flags&dma::Stamp::restored) && link::stampIdle(d.streamEnd) &&
            d.oldMemory==0xd3 && d.finalMemory==d.oldMemory && d.route.verified() &&
            d.deferred && d.deferredBaseline(d.preArmCount) && d.baselineChecks==2 &&
            !d.preArmCredit && !d.afterReadout() &&
            b.finished && !(b.flags&link::retained) && (b.flags&link::restored) &&
            b.isolated==link::all && b.prepared==3 && b.completed==3;
    }
    bool empty() const {
        const auto &r=control;
        const auto &d=timing;
        const auto &b=d.bus;
        return restored() && stoppedUS-startedUS>=activeUS && r.flags==stoppedFlags &&
            !(r.seen&0x400) && (r.state==3 || r.state==5 || r.state==6) && (r.seen&(1u<<r.state)) &&
            r.records<=1 && r.afterRecords==r.records && r.raw>=64 && r.raw<PXIeCrossStride && r.raw%8==0 &&
            (!r.afterRaw || (r.afterRaw>=r.raw && r.afterRaw<PXIeCrossStride && !((r.afterRaw)%8))) &&
            d.zeroCreditChecks==3 && !d.controllerHeld && !d.observed && !d.changed && !d.tags &&
            d.flags==(dma::Stamp::setup|dma::Stamp::resetOK|dma::Stamp::restored) &&
            d.hostBeginUS && !d.hostEndUS && b.fault==link::Fault::prerequisite &&
            b.failedAt==link::Phase::configure && b.flags==(link::restored|link::intact) &&
            !b.masterUS && b.count==UINT64_MAX;
    }
    uint64_t delta() const {
        cross::Index index{};
        const auto &r=control;
        const auto &d=timing;
        if (!restored() || stoppedUS-startedUS>=activeUS || r.flags!=record::success ||
            !(r.seen&0x400) || r.state!=10 || r.raw || !r.slotReady() ||
            d.statusAtCompletion!=0xc03 || d.hostEndUS<=d.hostBeginUS ||
            d.hostEndUS-d.hostBeginUS<stoppedUS || d.hostEndUS-d.hostBeginUS>r.elapsed ||
            d.timingOld!=r.oldControl || d.eventOld!=r.oldEvent || !d.bus.masterUS ||
            d.bus.masterUS>=50000 || d.bus.masterUS>d.hostEndUS-d.hostBeginUS ||
            !cross::routed(d,&index)) return 0;
        const auto &a=index.slots[0],&b=index.slots[1];
        // Only compare intervals. Clock domains have unrelated epochs.
        if (b.start<=a.reference || b.start-a.reference<PXIeCrossPostTicks ||
            b.reference-a.start+PXIeCrossPostTicks>uint64_t(stoppedUS)*200+512 ||
            a.reference-a.start<quiet[2].raw/64 ||
            a.stop<a.reference-a.start+PXIeCrossPostTicks ||
            b.stop<b.reference-b.start+PXIeCrossPostTicks) return 0;
        return b.reference-a.reference;
    }
    bool page(uint64_t selector,uint64_t id,uint64_t *v) const {
        const bool full=outcome==Outcome::received;
        const bool tone=receiver==Receiver::tone;
        const bool start=selector==(tone?PXIeToneStart:PXIeTickStart);
        if (!validReceiver(receiver) || !id || !v ||
            (!start && (selector<PXIeTickQuery || selector>PXIeTickEvents)) ||
            (full ? !delta() : (outcome!=Outcome::expired || !empty() || (!start && selector!=PXIeTickQuery))))
            return false;
        if (selector==PXIeTickDMA) {timing.meta(v); return true;}
        if (selector==PXIeTickDetails) {timing.details(v); return true;}
        if (selector==PXIeTickEvents) {timing.trace(v); return true;}
        auto &r=control;
        v[0]=pair(PXIeStampAPI,tone?(full?PXIeToneMarker:PXIeToneExpired):
                                     (full?PXIeTickMarker:PXIeTickExpired));
        v[1]=id;
        v[2]=pair(before.input,active.input);
        v[3]=pair(active.route,after.input);
        for (unsigned i=0;i<3;++i) v[4+i]=pair(quiet[i].us,quiet[i].raw);
        v[7]=pair(startedUS,stoppedUS);
        v[8]=pair(r.polls,r.seen);
        v[9]=pair(r.first,r.state);
        v[10]=pair(uint32_t(r.records),r.status);
        v[11]=pair(uint32_t(r.raw),uint32_t(r.afterRaw));
        v[12]=pair(r.flags,r.elapsed);
        v[13]=pair(r.reads,r.writes);
        v[14]=pair(r.oldEvent,r.oldControl);
        v[15]=pair(checks|(routeChecks<<16)|(uint32_t(receiver)<<24),r.finalState);
        return true;
    }
};

// Successful expiry consumes the binding as well. A disconnected endpoint
// or invalid receipt admits no subsequent BAR access or second start.
inline bool permits(const Report *p,uint64_t selector) {
    if (selector==PXIeTopazQuery) return true;
    if (!p) return selector<PXIeTickQuery || selector>PXIeTickEvents;
    const bool complete=p->outcome==Outcome::received;
    if (complete ? !p->delta() : (p->outcome!=Outcome::expired || !p->empty())) return false;
    return selector==PXIeTopazRecheck || selector==PXIeTickQuery ||
           (complete && selector>=PXIeTickDMA && selector<=PXIeTickEvents) ||
           selector==PXIeCalibrationQuery || (selector>=PXIeCalibrationFirst &&
           selector<PXIeCalibrationFirst+PXIeCalibrationPages);
}

template<class PCI,class Timer>
struct Trial final: dma::RecordEvents {
    using Capture=record::Capture<PCI,Timer,true,true,record::Layout::shared>;
    Capture c;
    Report &e;
    record::Result &r;
    uint64_t epoch=0,enabled=0;
    bool entered=false,cleaned=false,safe=false,expired=false;

    Trial(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,Report &out):
        c{pci,bar,timer,out.control,online},e(out),r(out.control) {deferred=true;}

    bool decoded() {
        uint16_t mode=0xffff;
        c.pci->ConfigurationRead16(4,&mode);
        return mode==2 || r.fail(Error::command);
    }
    // Read guards only. No output register is ever a write destination.
    bool idleOutputs() {
        uint32_t a=0,b=0,t=0;
        if (!decoded() || !c.get(firstPFI,a) || !c.get(secondPFI,b) || !c.get(trigger::tx,t) ||
            a || b || t) return r.fail(Error::unsafe);
        ++e.checks;
        return true;
    }
    bool prepare() {
        e.stage=1;
        if (!validReceiver(e.receiver) || !c.preflight() || !e.before.read(c) || !e.before.safe() || e.before.input!=2 ||
            e.before.route || !idleOutputs()) return r.fail(Error::unsafe);
        e.stage=2;
        if (!c.setup(true) || !decoded()) return false;
        r.stage=record::Stage::arm;
        uint32_t idle=0;
        if (!c.stop(idle,true) || !c.put(trigger::mux,15)) return false;
        e.selected=true;
        e.stage=3;
        // NI node 51 and node 36 use distinct internal selections. Neither
        // creates a route to a PFI or backplane output. The command pulse
        // is identical in both trials and does not identify its signal.
        const uint32_t input=e.receiver==Receiver::tone ? testTone:reference;
        if (!c.put(trigger::rx,input) || !c.put(trigger::mux,trigger::activeMux)) return false;
        for (unsigned i=0;i<2;++i) {
            if (!decoded() || !e.active.read(c) || !e.selectedInput()) return r.fail(Error::mode);
            ++e.routeChecks;
        }
        return true;
    }
    bool poll() {
        if (r.polls>=maxPolls || !decoded() || !c.put(0x20184,0x28) || !c.get(0x201a0,r.state) ||
            (r.state!=10 && !c.put(0x20184,8))) return r.fail(Error::timeout);
        if (r.state!=3 && r.state!=5 && r.state!=6 && r.state!=10) return r.fail(Error::state);
        if (!r.polls++) r.first=r.state;
        r.seen|=1u<<r.state;
        r.observe();
        return true;
    }
    bool pause(unsigned us) {
        const auto now=c.timer.nowUS();
        c.timer.delayUS(us);
        return (c.timer.nowUS()-now>=us && c.available()) || r.fail(Error::timeout);
    }
    bool quiet() {
        e.stage=4;
        epoch=c.timer.nowUS();
        if (!c.arm()) return false;
        while (e.sampled<3) {
            if (!poll()) return false;
            const auto t=c.timer.nowUS()-epoch;
            if (t>=maxQuiet) return r.fail(Error::timeout);
            if (!e.sampled && r.state==3) {
                if (!pause(pollUS)) return false;
                continue;
            }
            uint64_t raw=0,count=0;
            if (r.state!=5 || !c.counts(raw,count) || count || raw<64 || raw>=PXIeCrossStride || raw%8 ||
                (e.sampled && raw<=e.quiet[e.sampled-1].raw)) return r.fail(Error::count);
            if (!c.get(0x201f8,r.status) || r.status&0x100) return r.fail(Error::status);
            e.quiet[e.sampled++]={uint32_t(c.timer.nowUS()-epoch),uint32_t(raw)};
            if (e.sampled!=3 && !pause(quietUS)) return false;
        }
        return idleOutputs();
    }
    bool stopSource() {
        if (e.stopped || !e.started || !decoded() || !c.put(commandPort,1)) return false;
        e.stopped=true;
        e.stoppedUS=uint32_t(c.timer.nowUS()-epoch);
        return true;
    }
    bool observe() {
        e.stage=5;
        enabled=c.timer.nowUS();
        const auto age=enabled-epoch;
        if (age>=maxQuiet || r.writes+256>=Capture::writeBudget) return r.fail(Error::budget);
        e.startedUS=uint32_t(age);
        if (!c.put(commandPort,2)) return false;
        e.started=true;
        for (;;) {
            if (!pause(pollUS) || !poll()) return false;
            const auto t=c.timer.nowUS()-enabled;
            if (r.state!=10 && t<activeUS) continue;
            if (!stopSource() || !idleOutputs()) return false;
            e.stage=6;
            if (e.stoppedUS-e.startedUS>=maxActive || (r.state==10 && e.stoppedUS-e.startedUS>=activeUS))
                return r.fail(Error::timeout);
            if (!c.counts(r.raw,r.records) || !c.get(0x201f8,r.status) || r.status&0x100)
                return r.fail(Error::status);
            if (r.state!=10) {
                if (r.records>1 || r.raw<64 || r.raw>=PXIeCrossStride || r.raw%8) return r.fail(Error::count);
                expired=true;
                return false;
            }
            if (r.records!=2 || r.raw || r.status!=0xc03) return r.fail(Error::count);
            r.flags|=record::complete;
            e.stage=7;
            return true;
        }
    }
    template<class IO> bool configure(IO &io) {
        if (entered || !r.attempted || r.finished || !io.command(2) || !inspect(io)) return false;
        entered=true;
        if (!prepare() || r.oldEvent!=eventOld || r.oldControl!=timingOld ||
            !io.command(2) || !prepareStream(io) || !queueEarly(io)) return false;
        hostBeginUS=io.timer.nowUS();
        if (!quiet() || !observe()) return false;
        return c.pending && confirmComplete(io) && statusAtCompletion==0xc03;
    }
    template<class IO> bool transfer(IO &io) {
        if (!entered || expired || !e.stopped || e.checks!=3 || e.stage!=7 ||
            !controllerHeld || zeroCreditChecks!=4 || baselineChecks!=2 || preArmCredit ||
            !c.pending || !(r.flags&record::complete) || (r.flags&record::stopped) ||
            !io.command(6) || !grant(io) || !collect(io)) return false;
        hostEndUS=io.timer.nowUS();
        return true;
    }
    template<class IO> bool restore(IO &io) {
        if (!io.command(2) || !io.backend.online() || c.lost || bus.fault==link::Fault::disconnect) return false;
        if (entered && !cleaned) {
            cleaned=true;
            c.cleaning=true;
            c.cleanupStart=c.timer.nowUS();
            if (e.started && !e.stopped && !stopSource()) r.fail(Error::restore);
            if (controllerHeld && c.finishCapture()) e.stage=8;
            if (expired && c.pending && !(r.flags&record::complete) && c.stop(r.finalState,false)) {
                r.flags|=record::stopped;
                if (c.get(0x201f8,r.status) && c.counts(r.afterRaw,r.afterRecords) &&
                    !(r.status&0x100) && r.afterRecords==r.records) e.stage=8;
                else r.fail(Error::count);
            }
            if (!c.lost && e.selected && (r.flags&record::stopped)) {
                if (!c.put(trigger::rx,0x10000) || !c.put(trigger::mux,15)) r.fail(Error::restore);
            }
            c.cleanup();
            if (e.selected && !c.lost && (r.flags&record::idle)) {
                if (c.put(trigger::mux,0) && e.after.read(c) && e.after.restored(e.before) && idleOutputs())
                    e.deselected=true;
                else r.fail(Error::restore);
            }
        }
        if (c.lost || !io.backend.online()) return false;
        safe=dma::RecordEvents::restore(io);
        return safe;
    }
    template<class Backend> void run(bool valid,Backend &backend) {
        if (!validReceiver(e.receiver) || !r.begin() || e.outcome!=Outcome::fresh || !begin()) return;
        e.outcome=Outcome::fault;
        c.start=c.timer.nowUS();
        link::Test test(c.pci,c.bar,c.timer,backend,bus,this);
        test.run(valid && c.online && __atomic_load_n(c.online,__ATOMIC_ACQUIRE));
        e.timing=*this;
        if (!safe || !entered || !cleaned || e.stage!=8) r.fail(Error::cleanup);
        if (bus.flags&link::restored) r.flags|=record::restored;
        else r.fail(Error::restore);
        r.finished=true;
        r.stage=record::Stage::final;
        const auto elapsed=c.timer.nowUS()-c.start;
        r.elapsed=elapsed>UINT32_MAX ? UINT32_MAX:uint32_t(elapsed);
        if (r.error!=Error::none || !c.available()) return;
        e.stage=9;
        if (expired ? e.empty():bool(e.delta())) e.outcome=expired?Outcome::expired:Outcome::received;
        else r.fail(Error::count);
    }
};
} // namespace topaz::tick
