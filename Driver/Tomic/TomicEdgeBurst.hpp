#pragma once
#include "TomicFullBatch.hpp"
#include "TomicSegments.hpp"

// Only the fixed, disconnected high-impedance comparator sequence. The
// ordinary session always instantiates Local and has no path to a driver
// on the backplane. The shared session has a separate handoff policy.
namespace topaz::analog::burst {
struct Local { static constexpr bool shared=false; };
constexpr bool validCount(unsigned n) {return n==4 || n==8 || n==16;}
constexpr unsigned requestTag(unsigned n) {
    return n==4 ? PXIeBurstRequest:n==8 ? PXIeBurstEightRequest:n==16 ? PXIeBurstSixteenRequest:0;
}
constexpr unsigned format(unsigned n) {
    return n==4 ? PXIeBurstMarker:n==8 ? PXIeBurstEightMarker:n==16 ? PXIeBurstSixteenMarker:0;
}
template<unsigned N> struct Limits {
    static_assert(validCount(N));
    static constexpr unsigned observations=6*N-2;
    static constexpr unsigned allowance=(N-PXIeBurstCount)*PXIeBurstExtraUS;
    static constexpr unsigned armUS=PXIeBurstArmLimitUS+allowance;
    static constexpr unsigned setupUS=PXIeBurstSetupLimitUS+allowance;
    static constexpr unsigned totalUS=PXIeBurstTotalUS+allowance;
    static constexpr unsigned words=24+2*observations+32+dma::EventBatch<N>::traceWords;
};
static_assert(Limits<4>::words==PXIeBurstHeader && Limits<8>::words==194 && Limits<16>::words==330);
template<class PCI,class Timer,class Reference=Local,unsigned N=PXIeBurstCount> struct Transfer;
}

namespace topaz::dma::link {
// Disconnected steps, all with bus mastering off. The normal
// master limit still starts immediately before writing PCI command 6.
template<class P,class T,class R,unsigned N>
inline constexpr uint32_t prepareLimitUS<analog::burst::Transfer<P,T,R,N>> = analog::burst::Limits<N>::setupUS;
}

namespace topaz::analog::burst {
namespace fast=fullRate;
namespace link=dma::link;
constexpr unsigned slots=PXIeBurstCount, checkpointCount=PXIeBurstObservations, marker=PXIeBurstMarker;
using Events=dma::EventBatch<slots>;
using Layout=fast::Segmented<slots,true>;
static_assert(slots==4 && checkpointCount==6*slots-2 && Events::limit==168 && Layout::span==134217728);
constexpr unsigned expected(unsigned n) {return n<3 ? 0:1+(n-3)/6;}
constexpr unsigned gap(unsigned n) {return !n ? 0:(n%6==4 || n==1) ? 2000:30000;}
// Only a canonical full-rate edge key is accepted. The shared sender
// also checks it against the key authorized before opening the route.
constexpr bool approved(uint64_t key) {return key>=1 && key<=68;}
constexpr unsigned requestedSlots(uint64_t token) {
    const auto n=unsigned(token>>32)&255;
    return validCount(n) && token>>32==requestTag(n) && approved(uint32_t(token)) ? n:0;
}
constexpr bool accepts(uint64_t token,unsigned n=slots) {return validCount(n) && requestedSlots(token)==n;}

// This is only the local self-test. A precondition for the lease and
// again for configuring the comparator using the card's own sweep.
inline bool matches(const Profile &front,uint64_t key) {
    PXIeTomicEdgeChoice choice{};
    const auto limit=pxieTomicInternalLimitMV(front.rangeMV);
    return approved(key) && !front.split() && !front.acMask && !front.loadMask && front.word() &&
        pxieTomicEdgeChoice(key,&choice) && choice.input<2 &&
        choice.levelMV>=-limit && choice.levelMV<=limit;
}

struct Observation {
    uint32_t state=0,status=0,us=0;
    uint64_t raw=0,done=0;
    template<unsigned N=slots> bool valid(unsigned i) const {
        constexpr unsigned points=Limits<N>::observations;
        const bool last=i==points-1;
        return i<points && state==(last ? 10u:5u) && done==expected(i) && status==0xc03 &&
            us<Limits<N>::armUS && (last ? !raw:raw>=64 && raw%8==0 && raw<64ull*PXIeBurstMaxTicks);
    }
};
template<unsigned N> struct TrainReport {
    using Events=dma::EventBatch<N>;
    using Layout=fast::Segmented<N,true>;
    static constexpr unsigned slots=N, checkpointCount=Limits<N>::observations, marker=format(N);
    static constexpr unsigned timingBase=24+2*checkpointCount;
    static constexpr unsigned wordCount=timingBase+32+Events::traceWords;
    static_assert(wordCount==Limits<N>::words);
    FullEdge edge{};
    // On the widest ranges distinct requests can select exactly the
    // same pair of DACs. Keep the signed mV from the original request.
    int32_t requestedMV=0;
    Events timing{};
    Observation at[checkpointCount]{};
    unsigned taken=0,outputs=0;
    uint32_t serialAtArm=0,doneUS=0,latchedStatus=0;
    static constexpr uint32_t releasedStatus=0;
    bool restored() const {
        return edge.returned && outputs==slots+2 && edge.clockAfter==PXIeClockControl &&
            timing.bus.finished && (timing.bus.flags&link::restored) && !(timing.bus.flags&link::retained);
    }
    unsigned request() const { return edge.selection; }
    bool configure(const calibration::Result *cal,const Sweep *sweep,uint64_t key,bool shared=false) {
        PXIeTomicEdgeChoice x{};
        PXIeTomicPlan p{};
        auto &e=edge;
        if (!cal || !cal->ok() || !sweep || !sweep->ok()) return false;
        const auto &front=sweep->profile;
        if (!matches(front,key) || !pxieTomicEdgeChoice(key,&x) ||
            !pxieTomicEdgePlanForRange(cal->image,sizeof cal->image,key,front.filterMHz(),front.rangeMV,&p))
            return false;
        const bool widePilot=shared && front.key()==PXIeWidePilotFront;
        if (widePilot && (N!=4 || key!=34 ||
            !pxieTomicPilotPlan(cal->image,sizeof cal->image,PXIeStampAPI,&p))) return false;
        requestedMV=x.levelMV;
        e.selection=uint32_t(key);
        e.channel=x.input;
        e.rising=x.rising;
        if (!e.profile.resolve(*cal,e.rising,front.key()) || !e.profile.sameInputs(front) ||
            !e.planReverse(*cal,widePilot) || p.offsetDAC!=e.profile.bias[e.channel][center] ||
            !pxieTomicTDC(cal->image,sizeof cal->image,&e.bounds) || e.bounds.minCode<60 || e.bounds.maxCode>200)
            return false;
        e.profile.low[e.channel]=p.lowDAC;
        e.profile.high[e.channel]=p.highDAC;
        return true;
    }
    bool motion() const {
        if (taken!=checkpointCount || doneUS!=at[checkpointCount-1].us || latchedStatus!=0xc03 || outputs!=slots+2) return false;
        for (unsigned i=0;i<checkpointCount;++i) {
            if (!at[i].template valid<N>(i)) return false;
            if (i && (at[i].us<at[i-1].us+gap(i) ||
                (at[i].done==at[i-1].done && at[i].raw<=at[i-1].raw))) return false;
        }
        return true;
    }
    enum class Issue : uint32_t {
        none,selection,serial,control,source,slotsState,restore,receiver,clock,first,polls,
        duration,eventControl,eventData,eventOrigin,eventCredit,hostInterval,masterInterval,
        motion,index,latch,extent,spacing
    };
    struct Rejection {
        Issue issue=Issue::none;
        unsigned index=0;
        uint64_t measured=0,threshold=0;
        typename Layout::Failure record{};
    };
    // Keep the first failed condition before Error::count marks the capture
    // invalid. Neither this diagnostic nor the event payload can start readout.
    Rejection rejected{};
    // A complete, already stopped event transaction can explain why its
    // index failed without publishing any timestamps or addresses. Up to
    // ten three-bit tags per property, earliest tag in bits 0...2.
    unsigned orderGroups() const {
        static_assert(Events::completeWords==5*N && N%2==0);
        return rejected.issue==Issue::index && timing.recordReady() ? N/2:0;
    }
    uint32_t orderGroup(unsigned group) const {
        if (group>=orderGroups()) return 0;
        uint32_t value=0;
        for (unsigned i=0;i<10;++i)
            value|=uint32_t(timing.events[group*10+i]>>61)<<(3*i);
        return value;
    }
    template<bool internalSteps=true> Rejection inspectTime() const {
        if (!motion()) return {Issue::motion};
        Layout index;
        typename Layout::Failure why;
        if (!index.template parse<false,(N>4),internalSteps>(timing.events,timing.changed,edge.bounds,{},&why))
            return {Issue::index,why.index,0,0,why};
        // Every latch with an open slot must precede that slot's trigger.
        // Compare absolute counts even after multiple memory rollovers.
        for (unsigned i=0;i+1<checkpointCount;++i) {
            const auto *record=index.at(expected(i));
            if (!record) return {Issue::index,i};
            const uint64_t latest=(record->reference-record->start)*64;
            if (at[i].raw>latest) return {Issue::latch,i,at[i].raw,latest};
        }
        const auto first=index.at(0)->start,final=index.at(slots-1)->reference;
        const uint64_t limit=uint64_t(at[checkpointCount-1].us)*200+512;
        if (final<=first || final-first+PXIeCrossPostTicks>limit)
            return {Issue::extent,slots-1,final>first ? final-first+PXIeCrossPostTicks:0,limit};
        // Each return takes four 30 ms waits. Check a conservative lower
        // bound on spacing as well as the ordering in the hardware events.
        for (unsigned i=1;i<slots;++i) {
            const auto dt=index.at(i)->reference-index.at(i-1)->reference;
            if (dt<15000000) return {Issue::spacing,i,dt,15000000};
        }
        return {};
    }
    bool chronology() const {return inspectTime().issue==Issue::none;}
    template<bool internalSteps=true> Rejection inspect() const {
        const auto &e=edge;
        const auto &p=e.profile;
        const auto &r=e.control;
        const auto &d=timing;
        constexpr unsigned extra=5*(slots-2);
        // The two center DAC writes and capacitor trims are skipped when
        // already at defaults. All other preparation commands are fixed.
        const unsigned setupWrites=45+2*((p.bias[0][center]!=mid)+(p.bias[1][center]!=mid)+
                                            (p.cap[0]!=0)+(p.cap[1]!=0));
        PXIeTomicEdgeChoice choice{};
        if (!matches(p,e.selection) || !pxieTomicEdgeChoice(e.selection,&choice) ||
            e.channel!=choice.input || e.rising!=choice.rising || requestedMV!=choice.levelMV ||
            (!internalSteps && p.key()!=1000)) return {Issue::selection};
        if (e.serialWrites<7*extra || e.commands<3*extra ||
            e.waitUS<30000*extra || !p.accounting(true,e.rising,e.serialWrites-7*extra,
                e.commands-3*extra,e.waitUS-30000*extra) || serialAtArm!=setupWrites) return {Issue::serial};
        if (!r.attempted || !r.finished || r.error!=Error::none || r.code || r.flags!=record::success) return {Issue::control};
        if (e.stage!=10 || !e.returned || !e.source || !e.clock || !e.route || e.taken) return {Issue::source};
        if (!r.template stepBaseline<slots>() || !r.template slotReady<slots>() || r.ratio!=1 || r.routeTrace!=15 ||
            r.sources!=4 || r.emitted || r.stoppedMask!=0xffff || r.afterMask!=0xffff) return {Issue::slotsState};
        if (r.before!=1 || r.finalState!=1 || r.oldControl!=r.finalControl || r.oldEvent!=r.finalEvent) return {Issue::restore};
        const bool resumed=r.resumedJointSteps;
        if (!(resumed ? e.before.jointIdle() && e.previousReceiver==analogIdleRX :
                e.before.safe() && e.before.input==2 && !e.previousReceiver) ||
            e.before.route || e.active.output || e.after.output ||
            e.active.input!=0x46 || e.after.input!=0x3c076 || e.after.route || (e.active.route && e.active.route!=analogMux)) return {Issue::receiver};
        if (e.clockBefore!=PXIeClockControl || e.clockActive!=analogClock || e.clockAfter!=e.clockBefore) return {Issue::clock};
        if ((r.first!=3 && r.first!=5) || r.seen!=(r.first==3 ? 0x428u:0x420u)) return {Issue::first};
        if (r.status!=0xc03 || r.readyPolls<4+2*e.commands || r.readyPolls>r.reads ||
            r.polls<checkpointCount || r.polls>record::maxPolls+checkpointCount-1) return {Issue::polls};
        if (r.elapsed<e.waitUS+8000 || r.elapsed>Limits<N>::totalUS) return {Issue::duration};
        if (!d.deferred || !d.controllerHeld || d.statusAtCompletion!=0xc03) return {Issue::eventControl};
        if (!d.recordReady()) return {Issue::eventData};
        if (d.afterReadout()!=resumed || d.repeatedAnalog!=resumed || d.repeatedListener || d.repeatedLocal ||
            d.preArmCredit || d.timingOld!=r.oldControl || d.eventOld!=r.oldEvent) return {Issue::eventOrigin};
        if (d.zeroCreditChecks!=4 || d.baselineChecks!=2 || d.observed!=40*slots || d.left!=8 ||
            d.tags!=0xbc) return {Issue::eventCredit};
        if (!d.hostBeginUS || d.hostEndUS<=d.hostBeginUS ||
            d.hostEndUS-d.hostBeginUS<at[checkpointCount-1].us || d.hostEndUS-d.hostBeginUS>d.bus.elapsed || d.bus.elapsed>r.elapsed ||
            d.hostEndUS-d.hostBeginUS>=Limits<N>::setupUS) return {Issue::hostInterval};
        if (!d.bus.masterUS || d.bus.masterUS>=link::limitUS || d.bus.masterUS>d.hostEndUS-d.hostBeginUS)
            return {Issue::masterInterval};
        return inspectTime<internalSteps>();
    }
    template<bool internalSteps=true> bool ok() const {return rejected.issue==Issue::none && inspect<internalSteps>().issue==Issue::none;}
    bool encode(uint64_t *v,uint64_t id) const {
        if (!v || !id || !ok()) return false;
        const auto &e=edge;
        const auto &p=e.profile;
        const auto &r=e.control;
        v[0]=pair(PXIeStampAPI,marker);
        v[1]=id;
        v[2]=pair(e.selection,p.key());
        v[3]=pair(packed(p.low[e.channel],p.high[e.channel]),packed(p.cap[0],p.cap[1]));
        v[4]=pair(e.serialWrites,e.commands);
        v[5]=pair(e.waitUS,r.elapsed);
        v[6]=pair(r.reads,r.writes);
        v[7]=pair(r.flags,r.status);
        v[8]=pair(r.polls,r.seen);
        v[9]=pair(e.before.input,e.after.input);
        v[10]=pair(e.active.input,e.active.route);
        v[11]=pair(r.first,r.finalState);
        v[12]=pair(serialAtArm,outputs);
        v[13]=pair(taken,at[checkpointCount-1].us);
        v[14]=pair(packed(p.bias[0][down],p.bias[0][up]),packed(p.bias[1][down],p.bias[1][up]));
        const uint32_t ratioAndLevel=r.ratio | (uint32_t(uint8_t(requestedMV))<<8);
        v[15]=pair(packed(e.reverse[0],e.reverse[1]),packed(e.reverse[2],ratioAndLevel));
        v[16]=pair(p.bias[0][center],p.bias[1][center]);
        v[17]=pair(r.stoppedMask,r.afterMask);
        v[18]=pair(e.clockBefore,e.clockActive);
        v[19]=pair(e.clockAfter,r.emitted);
        v[20]=pair(e.before.route,e.after.route);
        v[21]=pair(r.readyPolls,r.sources);
        v[22]=pair(uint32_t(r.records),uint32_t(r.afterRecords));
        v[23]=pair(r.state,r.routeTrace);
        for (unsigned i=0;i<checkpointCount;++i) {
            const auto &a=at[i];
            v[24+2*i]=pair(a.us,uint32_t(a.raw));
            v[25+2*i]=pair(packed(a.state,uint32_t(a.done)),a.status);
        }
        timing.meta(v+timingBase);
        timing.details(v+timingBase+16);
        timing.trace(v+timingBase+32);
        return true;
    }
};

using Report=TrainReport<slots>;

template<class PCI,class Timer,class Reference,unsigned N>
struct Transfer final:dma::EventBatch<N> {
    static_assert(validCount(N));
    using Report=TrainReport<N>;
    using Events=dma::EventBatch<N>;
    static constexpr unsigned slots=N, checkpointCount=Limits<N>::observations;
    using Events::deferred, Events::begin, Events::bus, Events::timingOld, Events::eventOld;
    using Events::hostBeginUS, Events::hostEndUS, Events::statusAtCompletion;
    using Events::controllerHeld, Events::zeroCreditChecks, Events::baselineChecks, Events::preArmCredit;
    Reference reference{};
    using Probe=Detect<PCI,Timer,record::Layout::shared,slots,true>;
    Probe b;
    Report &out;
    bool entered=false,cleaned=false,safeExit=false;
    Transfer(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,Report &o):
        b(pci,bar,timer,o.edge,online),out(o) { deferred=true; }
    bool checkOutputs() {
        auto &c=b.c;
        uint32_t a=0,z=0,t=0;
        if (!b.serial.command(2) || !c.get(0x20a30,a) || !c.get(0x20a34,z) ||
            !c.get(trigger::tx,t) || a || z) return b.r.fail(Error::unsafe);
        if constexpr (Reference::shared) {
            if (!reference.expectedOutput(t)) return b.r.fail(Error::unsafe);
        } else if (t) return b.r.fail(Error::unsafe);
        ++out.outputs;
        return true;
    }
    bool observe() {
        const auto i=out.taken;
        auto &r=b.r;
        auto &c=b.c;
        if (i>=checkpointCount) return r.fail(Error::context);
        auto &p=out.at[i];
        if constexpr (Reference::shared)
            if (!reference.expectedOutput(0)) return r.fail(Error::context);
        for (unsigned k=0;k<record::maxPolls;++k) {
            if (!b.serial.command(2) || c.timer.nowUS()-b.epoch>=Limits<N>::armUS)
                return r.fail(Error::timeout);
            ++r.polls;
            if (!c.put(0x20184,0x28) || !c.get(0x201a0,r.state) ||
                (r.state!=10 && !c.put(0x20184,8))) return false;
            if (r.polls==1) r.first=r.state;
            if (r.state!=3 && r.state!=5 && r.state!=10) return r.fail(Error::state);
            r.observe();
            r.seen|=1u<<r.state;
            if (!i && r.state==3) { c.timer.pause();continue; }
            p.state=r.state;
            if (!c.counts(p.raw,p.done) || !c.get(0x201f8,p.status)) return false;
            const auto elapsed=c.timer.nowUS()-b.epoch;
            if (elapsed>=Limits<N>::armUS) return r.fail(Error::timeout);
            p.us=uint32_t(elapsed);
            ++out.taken;
            if (!p.template valid<N>(i)) return r.fail(Error::count);
            if (i && (p.us<out.at[i-1].us+gap(i) ||
                (out.at[i-1].done==p.done && p.raw<=out.at[i-1].raw))) return r.fail(Error::count);
            return true;
        }
        return r.fail(Error::timeout);
    }
    bool settle() {
        const auto start=b.c.timer.nowUS();
        b.c.timer.delayUS(2000);
        return (b.c.timer.nowUS()-start>=2000 || b.r.fail(Error::timeout)) && observe();
    }
    bool crossings() {
        auto &e=b.e;
        auto &r=b.r;
        e.stage=4;
        b.epoch=b.c.timer.nowUS();
        out.serialAtArm=b.serial.writes;
        if (!checkOutputs() || !b.c.arm() || !observe() || !settle()) return false;
        e.stage=5;
        if (!b.bias(1-e.channel,e.rising) || !observe()) return false;
        if constexpr (Reference::shared) {
            if (!reference.connect(b,out)) return r.fail(Error::context);
        }
        for (unsigned i=0;i<slots;++i) {
            e.stage=6;
            if (!checkOutputs()) return false;
            if constexpr (Reference::shared) {
                if (!reference.pulse.event(b,i,out.at[out.taken-1].us)) return false;
            } else if (!b.bias(e.channel,e.rising)) return false;
            if (!observe()) return false;
            if (i+1==slots) break;
            e.stage=7;
            if (!settle()) return false;
            // Never cross back in one large jump. Each observation must
            // still have exactly i+1 records and a growing open counter.
            for (unsigned j=0;j<3;++j)
                if (!b.serial.input(e.channel,e.reverse[j],latch,2) || !observe()) return false;
            if (!b.bias(e.channel,!e.rising) || !observe()) return false;
        }
        e.stage=8;
        out.doneUS=out.at[checkpointCount-1].us;
        out.latchedStatus=out.at[checkpointCount-1].status;
        if (!checkOutputs() || !out.motion()) return r.fail(Error::count);
        r.flags|=record::complete;
        r.raw=out.at[checkpointCount-1].raw;
        r.records=out.at[checkpointCount-1].done;
        return true;
    }
    bool observeReferences() {
        if constexpr (!Reference::shared) return crossings();
        else {
            if (!reference.select(b)) return false;
            const bool captured=crossings();
            // Never release the sender to request event DMA on a partial
            // sequence, or before the transmitter is back at idle.
            if (!reference.remove(b)) return b.r.fail(Error::restore);
            if (!captured || !reference.handoff(b)) return b.r.fail(Error::context);
            return true;
        }
    }
    template<class IO> bool configure(IO &io) {
        auto &r=b.r;
        if (entered || !r.attempted || r.finished || !io.command(2) || !this->inspect(io)) return false;
        entered=true;
        if (!b.prepare() || r.oldEvent!=eventOld || r.oldControl!=timingOld ||
            !io.command(2) || !this->prepareStream(io) || !this->queueEarly(io)) return false;
        hostBeginUS=io.timer.nowUS();
        if (!observeReferences() || !b.c.pending || !io.command(2) || !this->confirmComplete(io) ||
            statusAtCompletion!=0xc03 || !b.serial.identity(analogClock)) return r.fail(Error::count);
        return true;
    }
    template<class IO> bool transfer(IO &io) {
        if constexpr (Reference::shared) reference.masterOn=io.masterStart;
        if (!entered || !controllerHeld || zeroCreditChecks!=4 || baselineChecks!=2 ||
            preArmCredit || !b.c.pending || !(b.r.flags&record::complete) || b.r.flags&record::stopped ||
            !io.command(6) || !this->grant(io) || !this->collect(io)) return false;
        hostEndUS=io.timer.nowUS();
        return true;
    }
    template<class IO> bool restore(IO &io) {
        if (!io.command(2) || !io.backend.online() || b.c.lost || bus.fault==link::Fault::disconnect) return false;
        if constexpr (Reference::shared)
            if (bus.flags&link::disabled) reference.masterOff=io.timer.nowUS();
        if (entered && !cleaned) {
            cleaned=true;
            if (controllerHeld && b.c.finishCapture()) b.e.stage=9;
            if (!b.c.lost && io.command(2)) b.e.returned=b.restore();
            if (!b.e.returned) b.r.fail(Error::cleanup);
        }
        if (b.c.lost || !io.backend.online()) return false;
        safeExit=Events::restore(io);
        return safeExit;
    }
    template<class Backend>
    void run(const calibration::Result *cal,const Sweep *sweep,uint64_t key,Backend &backend) {
        auto &r=b.r;
        auto &e=b.e;
        auto &c=b.c;
        if (!r.begin() || !begin()) return;
        const auto accepted=[&] {
            if constexpr (Reference::shared)
                return sweep && reference.acceptsFront(sweep->profile.key(),key);
            return true;
        };
        const bool valid=accepted() &&
            c.online && __atomic_load_n(c.online,__ATOMIC_ACQUIRE) && out.configure(cal,sweep,key,Reference::shared);
        c.start=c.timer.nowUS();
        link::Test test(c.pci,c.bar,c.timer,backend,bus,this);
        test.run(valid);
        out.timing=*this;
        if (!safeExit || !entered || !cleaned || e.stage!=9) r.fail(Error::cleanup);
        if (bus.flags&link::restored) r.flags|=record::restored;
        else r.fail(Error::restore);
        r.finished=true;
        r.stage=record::Stage::final;
        e.serialWrites=b.serial.writes;
        e.commands=b.serial.commands;
        e.waitUS=b.serial.spent;
        const auto elapsed=c.timer.nowUS()-c.start;
        r.elapsed=elapsed>UINT32_MAX ? UINT32_MAX : uint32_t(elapsed);
        if (r.error!=Error::none || !c.available() || !b.serial.command(0)) return;
        e.stage=10;
        // Only the analog source has a five-word internal step. The
        // backplane receiver stays on its strict four-word digital path.
        out.rejected=out.inspect();
        if (out.rejected.issue!=Report::Issue::none) r.fail(Error::count);
    }
};

template<unsigned N> class TrainSession {
    static constexpr unsigned slots=N;
    using Report=TrainReport<N>;
    using Layout=fast::Segmented<N,true>;
    fast::SlotReader<slots> reader{};
    Report result{};
    bool attempted=false,started=false,badSignal=false;
    fast::Response response[slots]{};
public:
    const Report &outcome() const {return result;}
    const FullEdge &report() const {return result.edge;}
    bool ready() const {return started && !badSignal && reader.active && reader.fault==fast::Fault::none;}
    bool complete() const {
        if (!started || badSignal || !reader.complete()) return false;
        for (const auto &shape:response) if (!shape.valid(result.edge.channel,result.edge.rising)) return false;
        return true;
    }
    fast::Fault fault() const {return badSignal ? fast::Fault::response:reader.fault;}
    unsigned framesRead() const {return reader.accepted;}
    unsigned transfers() const {return reader.transfers;}
    template<class PCI,class Timer,class Backend,class Release>
    bool acquire(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,
                 const calibration::Result *cal,const Sweep *sweep,uint64_t key,
                 Backend &backend,Release release) {
        if (attempted) return false;
        attempted=true;
        Transfer<PCI,Timer,Local,N> run(pci,bar,timer,online,result);
        run.run(cal,sweep,key,backend);
        release(&backend,result.timing.bus);
        if (!result.ok() || !run.b.c.available() || !run.b.serial.command(0)) return false;
        Layout index;
        started=index.template parse<false,(N>4),true>(result.timing.events,result.timing.changed,result.edge.bounds) && reader.beginSegments(index);
        return started;
    }
    template<class Get>
    bool next(unsigned n,fast::Frame &out,Get get) {
        if (!ready() || !reader.next(n,out,get)) return false;
        const unsigned local=n%fast::Reader::frames;
        if (!local) return true;
        auto &shape=response[out.segment];
        if (!shape.add(out) || (local==fast::count && !shape.valid(result.edge.channel,result.edge.rising))) {
            badSignal=true;
            return false;
        }
        return true;
    }
};
using Session=TrainSession<slots>;
} // namespace topaz::analog::burst
