#pragma once
#include "TomicCoupled.hpp"
#include "TomicEdgeBurst.hpp"
#include "TomicPulseClock.hpp"

namespace topaz::analog::jointBurst {
template<class PCI,class Timer,unsigned N=4> struct Listen;
}
namespace topaz::dma::link {
template<class P,class T,unsigned N>
inline constexpr uint32_t prepareLimitUS<analog::jointBurst::Listen<P,T,N>> = analog::burst::Limits<N>::setupUS;
}

// One comparator on A. The references are driven by the fixed
// sequence in TomicEdgeBurst. Only the explicit pulse series enables PFI 1.
namespace topaz::analog::jointBurst {
namespace fast=fullRate;
namespace link=dma::link;
using dma::pair;
using dma::missing;
using Events=burst::Events;
constexpr unsigned slots=burst::slots;
constexpr uint32_t deadline=PXIeBurstArmLimitUS+coupled::handoffUS;

// A's legacy port token means A0 rising at zero. Non-default settings
// use the same 68 settings as the local comparator.
// B always receives the digital reference and accepts only its port.
struct Request {
    uint64_t wire;
    constexpr uint32_t key() const {
        const auto code=wire>>8;
        return wire==2 ? 33:((wire&255)==2 && burst::approved(code) && code!=33 ? uint32_t(code):0);
    }
    constexpr bool accepts(bool sender) const {return sender ? key()!=0:wire==3;}
};

template<unsigned N> struct Profile {
    static_assert(burst::validCount(N));
    // Only a committed series of four A1 reference events may use
    // the 1 Vpp high-impedance bypass setting. The legacy path stays
    // fixed at 20 MHz, including every eight- and sixteen-event train.
    static constexpr bool front(uint64_t preset,bool series,bool source,Request request) {
        return request.accepts(source) && (preset==1000 ||
            (N==4 && series && preset==PXIeWidePilotFront && (!source || request.key()==34)));
    }
    static constexpr uint32_t marker=N==4 ? PXIeJointBurstMarker:N==8 ? PXIeJointEightMarker:PXIeJointSixteenMarker;
    // Host can check this notice before either handshake. Never derive
    // a record count, marker or timer from a caller-writable page.
    static uint64_t value() {return pair(PXIeStampAPI,marker);}
    static bool intact(const PXIeBarrier *p) {
        if constexpr (N==4) return true;
        return p && PXIeWaiting(p)==value() && !PXIeReleased(p);
    }
};

template<unsigned N> struct TrainEmitter : coupled::Handoff {
    PXIeBarrier *notice=nullptr;
    using Report=burst::TrainReport<N>;
    static constexpr unsigned deadline=burst::Limits<N>::armUS+coupled::handoffUS;
    static constexpr bool shared=true;
    uint64_t startTicket=0,doneTicket=0,confirmedRaw=0;
    uint32_t expectedKey=33,expectedFront=1000;
    PulseClock pulse{};
    bool acceptsFront(uint64_t preset,uint64_t key) const {
        return accepts(key) && preset==expectedFront &&
            (preset==1000 || (N==4 && key==34 && preset==PXIeWidePilotFront));
    }
    bool accepts(uint64_t key) const {return key==expectedKey && burst::approved(key);}
    bool expectedOutput(uint32_t t) const {
        if (!Profile<N>::intact(notice)) return false;
        if (!drive) return !t && returned.fresh();
        return !off && (!t || t==cross::enabled) && returned.fresh() &&
            PXIeWaiting(armed.page)==startTicket && PXIeReleased(armed.page)==startTicket;
    }
    template<class Detector> bool select(Detector &d) {
        auto &e=d.e;
        PXIeTomicEdgeChoice choice{};
        if ((pulse.requested && (N!=4 || expectedFront!=PXIeWidePilotFront || expectedKey!=34)) ||
            !Profile<N>::intact(notice) || !fresh() || e.stage!=3 || !accepts(e.selection) || !pxieTomicEdgeChoice(e.selection,&choice) ||
            e.channel!=choice.input || e.rising!=choice.rising || !e.profile.word() ||
            !acceptsFront(e.profile.key(),e.selection) || d.r.rearmed!=d.r.resumedJointSteps ||
            !(d.r.resumedJointSteps ? N==4 && e.previousReceiver==analogIdleRX && e.before.jointIdle() :
                !e.previousReceiver && e.before.safe() && !e.before.route) ||
            e.active.output || !d.serial.command(2))
            return d.r.fail(Error::context);
        start=d.c.timer.nowUS();
        if (!d.c.put(trigger::rx,coupled::routedRX)) return false;
        selected=true;
        return true;
    }
    template<class Detector> bool connect(Detector &d,const Report &report) {
        auto &c=d.c;
        if (!selected || drive || !c.pending || d.r.state!=5 || d.r.error!=Error::none ||
            report.taken!=3 || !report.at[2].template valid<N>(2) || !wait(d,armed,&startTicket) || !returned.fresh() ||
            !d.serial.command(2)) return false;
        // Confirm that A is still waiting after B armed. No pulse and no
        // transmitter if the route changed or a spurious edge was counted.
        uint32_t state=0,tx=missing;
        uint64_t raw=0,count=0;
        if (!c.put(0x20184,0x28) || !c.get(0x201a0,state) || state!=5 || !c.put(0x20184,8) ||
            !c.counts(raw,count) || count || (raw&7) || raw<report.at[2].raw ||
            raw>=64ull*PXIeBurstMaxTicks || !c.get(trigger::tx,tx) || tx ||
            !Profile<N>::intact(notice) || PXIeWaiting(armed.page)!=startTicket ||
            PXIeReleased(armed.page)!=startTicket) return false;
        confirmedRaw=raw;
        requested=c.timer.nowUS();
        drive=true;
        return c.put(trigger::tx,cross::enabled) && c.get(trigger::tx,enableRead) &&
            (!enableRead || enableRead==cross::enabled);
    }
    template<class Detector> bool handoff(Detector &d) {
        if (!pulse.sealed() || !off || !restored || !drive || d.r.error!=Error::none ||
            !wait(d,returned,&doneTicket) || !Profile<N>::intact(notice) || PXIeWaiting(armed.page)!=startTicket ||
            PXIeReleased(armed.page)!=startTicket) return false;
        end=d.c.timer.nowUS();
        return timed<deadline>();
    }
    bool sealed(const Report &r) const {
        return pulse.sealed() && acceptsFront(r.edge.profile.key(),r.request()) && r.template ok<true>() && timed<deadline>() &&
            start>=r.timing.hostBeginUS && end<=masterOn && masterOn<masterOff &&
            masterOff-masterOn>=r.timing.bus.masterUS && masterOn<r.timing.hostEndUS &&
            armed.polls && returned.polls && startTicket>=start+r.at[2].us && startTicket<=armed.opened &&
            confirmedRaw>=r.at[2].raw && confirmedRaw<64ull*PXIeBurstMaxTicks && !(confirmedRaw&7) &&
            doneTicket>=released && doneTicket<=returned.opened &&
            released>=start+r.doneUS && released-requested<burst::Limits<N>::armUS &&
            returned.opened>=released && returned.confirmed<=end;
    }
};
using Emitter=TrainEmitter<4>;
template<class PCI,class Timer,unsigned N=4>
using Source=burst::Transfer<PCI,Timer,TrainEmitter<N>,N>;


// B observes a separate wait per record with no software reference. Latch the
// completed-slot counter whenever the controller is waiting. A polling
// interval can skip a short posttrigger state, never a completed slot.
template<unsigned N> struct TrainReceiver {
    static_assert(N==4 || N==8 || N==16);
    using Layout=typename fast::CoupledTrain<N>::Sink;
    using Events=dma::EventBatch<N>;
    static constexpr unsigned slots=N, deadline=burst::Limits<N>::armUS+coupled::handoffUS;
    // Keep the existing MMIO count ceilings. Polling scales with the
    // number of deliberately slow internal steps, never with input data.
    static constexpr unsigned polls=384, intervalUS=500*N;
    static_assert(polls*intervalUS>deadline && intervalUS<=coupled::handoffUS/4);
    static_assert(5*polls+160<PXIeStreamMaxReads && 3*polls+128<PXIeStreamMaxWrites);
    cross::Evidence state{};
    Events timing{};
    uint64_t seen[slots]{},raw[slots]{},completed=0,ticket=0;
    unsigned visits=0,waitingPolls=0,at[slots]{};
    bool valid() const {
        const auto &s=state;
        const auto &r=s.control;
        const auto &d=timing;
        if (visits!=slots || !s.attempted || s.source || !s.timed || !s.masterRequested || !s.announced ||
            s.driveRequested || s.releaseIssued || s.enableRead!=missing || s.outputOn || s.outputOff ||
            !s.changed || s.stage!=9 || s.peerWait || !s.before.listenerReady(r.resumedJointSteps) ||
            !s.active.listenerActive(s.before,r.resumedJointSteps) ||
            !s.after.listenerRestored(s.before,r.resumedJointSteps) || !r.attempted || !r.finished ||
            !r.template slotReady<slots>() || !r.template stepBaseline<slots>() || r.flags!=record::success ||
            r.before!=1 || r.finalState!=1 || r.error!=Error::none || r.code || r.emitted || r.sources!=4 ||
            r.status!=0xc03 || r.ratio!=1 || r.routeTrace!=15 || r.oldControl!=r.finalControl ||
            r.oldEvent!=r.finalEvent || r.stoppedMask!=link::all || r.afterMask!=link::all ||
            (r.first!=3 && r.first!=5) || (r.seen&0x420)!=0x420 || (r.seen&~0x468u) ||
            r.polls<slots+1 || r.polls>polls || !s.epoch || s.epoch>s.armed ||
            s.armed>seen[0] || seen[slots-1]>=completed || completed-s.armed>=deadline ||
            ticket<completed || ticket>s.barrierOpen || s.barrierOpen>s.barrierConfirmed ||
            !s.barrierPolls || s.barrierPolls>PXIeBarrierMaxPolls ||
            s.barrierConfirmed-ticket>=PXIeBarrierLimitUS || s.barrierConfirmed>s.masterStart ||
            s.masterStart>=s.masterReleased || s.masterReleased>s.finishedAt ||
            s.finishedAt-s.epoch!=r.elapsed || r.elapsed>=burst::Limits<N>::setupUS) return false;
        if (waitingPolls<slots || waitingPolls>=r.polls ||
            r.reads!=97+r.polls+r.idlePolls+r.readyPolls+r.configPolls+4*waitingPolls ||
            r.writes!=50+2*(r.polls+r.idlePolls)+waitingPolls) return false;
        if (!d.deferred || !d.controllerHeld || !d.ok() || d.statusAtCompletion!=r.status ||
            d.afterReadout()!=r.resumedJointSteps || d.repeatedListener!=r.resumedJointSteps ||
            d.repeatedAnalog || d.repeatedLocal || d.preArmCredit || !d.deferredBaseline(d.preArmCount) ||
            d.zeroCreditChecks!=4 || d.baselineChecks!=2 || d.tags!=0x9c ||
            d.timingOld!=r.oldControl || d.eventOld!=r.oldEvent || d.changed!=Layout::words ||
            d.observed!=Layout::timeBytes || d.left!=Events::limit-Layout::timeBytes ||
            d.hostBeginUS<s.epoch || d.hostBeginUS>s.armed || d.hostEndUS<s.masterStart ||
            d.hostEndUS>s.masterReleased || !d.bus.masterUS || d.bus.masterUS>=link::limitUS ||
            d.bus.masterUS>s.masterReleased-s.masterStart || d.bus.elapsed>r.elapsed ||
            d.hostEndUS-d.hostBeginUS>d.bus.elapsed) return false;
        Layout layout;
        if (!layout.template parse<(N>4)>(d.events,d.changed) ||
            !layout.at(0) || layout.at(0)->start<=d.previousReference) return false;
        for (unsigned i=0;i<slots;++i) {
            const auto *record=layout.at(i);
            if (!record || !at[i] || at[i]>=r.polls || (i && (at[i]<=at[i-1] || seen[i]<=seen[i-1])) || raw[i]<64 || (raw[i]&7) ||
                raw[i]>=64ull*PXIeBurstMaxTicks || raw[i]>(record->reference-record->start)*64) return false;
            if (i && record->reference-layout.at(i-1)->reference<15000000) return false;
        }
        return layout.at(slots-1)->reference-layout.at(0)->start+PXIeCrossPostTicks <=
            (completed-s.armed)*200+512;
    }
};
using Receiver=TrainReceiver<4>;
template<class PCI,class Timer,unsigned N> struct Listen final:dma::EventBatch<N> {
    using Events=dma::EventBatch<N>;
    using Receiver=TrainReceiver<N>;
    using Events::begin, Events::bus, Events::deferred, Events::timingOld, Events::eventOld;
    using Events::controllerHeld, Events::baselineChecks, Events::zeroCreditChecks;
    using Events::preArmCredit, Events::preArmCount, Events::statusAtCompletion;
    using Events::hostBeginUS, Events::hostEndUS, Events::route;
    using Events::remaining, Events::stream, Events::transferMask, Events::running;
    static constexpr unsigned slots=N,deadline=Receiver::deadline;
    using Detector=cross::Burst<false,PCI,Timer,true,slots>;
    Detector b;
    Receiver &out;
    PXIeBarrier *armed,*notice;
    cross::Barrier finished;
    bool entered=false,cleaned=false;
    Listen(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,Receiver &r,
           PXIeBarrier *open,PXIeBarrier *close,PXIeBarrier *profile=nullptr):
        b(pci,bar,timer,r.state,online),out(r),armed(open),notice(profile),finished{close} { deferred=true; }

    bool intact() const {
        return Profile<N>::intact(notice) && PXIeWaiting(armed)==out.seen[0] && !PXIeReleased(armed);
    }
    bool observe() {
        auto &s=b.e;
        auto &r=b.r;
        auto &c=b.c;
        while (r.polls<Receiver::polls) {
            const uint64_t now=c.timer.nowUS();
            if (now-s.armed>=deadline || !b.command(2) || !intact() || !finished.fresh())
                return r.fail(Error::context);
            if (!c.put(0x20184,0x28) || !c.get(0x201a0,r.state) ||
                (r.state!=10 && !c.put(0x20184,8))) return false;
            if (r.state!=3 && r.state!=5 && r.state!=6 && r.state!=10) return r.fail(Error::state);
            if (!r.polls++) r.first=r.state;
            r.observe();
            r.seen|=1u<<r.state;
            if (r.state==5) {
                ++out.waitingPolls;
                uint64_t raw=0,n=0;
                if (!c.counts(raw,n) || raw<64 || raw%8 || raw>=64ull*PXIeBurstMaxTicks ||
                    n>=slots || n>out.visits || n+1<out.visits) return r.fail(Error::count);
                if (n==out.visits) {
                    out.raw[n]=raw;
                    out.seen[n]=now;
                    out.at[n]=r.polls;
                    ++out.visits;
                    if (!n) {
                        uint64_t zero=0;
                        if (!now || !__atomic_compare_exchange_n(&armed->waiting,&zero,now,0,
                                __ATOMIC_RELEASE,__ATOMIC_RELAXED)) return r.fail(Error::context);
                        s.announced=true;
                    }
                }
            } else if (r.state==10) {
                if (out.visits!=slots || !s.announced) return r.fail(Error::count);
                out.completed=c.timer.nowUS();
                r.flags|=record::complete;
                return true;
            }
            c.timer.delayUS(out.visits ? Receiver::intervalUS:500);
        }
        return r.fail(Error::timeout);
    }
    template<class IO> bool configure(IO &io) {
        auto &s=b.e;
        auto &r=b.r;
        if (entered || !s.attempted || !r.attempted || r.finished || !io.command(2) ||
            !this->inspect(io)) return false;
        entered=true;
        if (!b.selectInput() || r.oldEvent!=eventOld || r.oldControl!=timingOld ||
            !io.command(2) || !this->prepareStream(io) || !this->queueEarly(io)) return false;
        hostBeginUS=io.timer.nowUS();
        if (!b.startCapture() || !observe() || r.error!=Error::none || !io.command(2) ||
            !b.observeCounts() || r.raw || r.records!=slots || !this->confirmComplete(io) ||
            statusAtCompletion!=0xc03) return r.fail(Error::count);
        // The arm ticket belongs to the first slot. Open a
        // separate, short completion wait. No descriptor is installed.
        out.ticket=io.timer.nowUS();
        if (!finished.wait(out.ticket,io.timer,[&]{
            return io.backend.online() && b.c.available() && io.command(2) && intact();
        })) return r.fail(Error::timeout);
        s.barrierOpen=finished.opened;
        s.barrierConfirmed=finished.confirmed;
        s.barrierPolls=finished.polls;
        uint32_t credit=0,mode=0,busMode=0,op=0;
        uint64_t count=0;
        if (!intact() || !io.command(2) || !io.get(remaining,credit) || credit ||
            !io.get(stream,mode) || (mode&transferMask)!=running ||
            !io.get(0xa4,busMode) || busMode!=link::originalMode || !io.get(0x2258,op) ||
            (op&3)!=2 || !io.readAddress(0x22a0,count) || count!=preArmCount ||
            !route.check(io)) return r.fail(Error::unsafe);
        return true;
    }
    template<class IO> bool transfer(IO &io) {
        b.e.masterStart=io.masterStart;
        if (!entered || !controllerHeld || zeroCreditChecks!=4 || baselineChecks!=2 ||
            preArmCredit || !b.c.pending || !(b.r.flags&record::complete) || b.r.flags&record::stopped ||
            !intact() || PXIeWaiting(finished.page)!=out.ticket || PXIeReleased(finished.page)!=out.ticket ||
            !io.command(6) || !this->grant(io) || !this->collect(io)) return false;
        hostEndUS=io.timer.nowUS();
        return true;
    }
    template<class IO> bool restore(IO &io) {
        if (!io.command(2)) return false;
        if (bus.flags&link::disabled) b.e.masterReleased=io.timer.nowUS();
        if (entered && !cleaned) {
            b.restoreInput(controllerHeld);
            cleaned=true;
        }
        return !b.c.lost && io.backend.online() && Events::restore(io);
    }
    template<class Backend> void run(Backend &backend) {
        auto &s=b.e;
        auto &r=b.r;
        auto &c=b.c;
        if (s.attempted || !r.begin() || !begin()) return;
        s.attempted=true;
        s.timed=true;
        c.start=s.epoch=c.timer.nowUS();
        link::Test test(c.pci,c.bar,c.timer,backend,bus,this);
        test.run(Profile<N>::intact(notice) && armed!=finished.page && cross::Barrier{armed}.fresh() && finished.fresh());
        s.masterRequested=(bus.flags&link::requested)!=0;
        if (!entered || !cleaned || !(r.flags&record::counted)) r.fail(Error::context);
        if (bus.flags&link::restored) r.flags|=record::restored;
        else r.fail(Error::restore);
        r.finished=true;
        r.stage=record::Stage::final;
        s.finishedAt=c.timer.nowUS();
        const auto elapsed=s.finishedAt-c.start;
        r.elapsed=elapsed>UINT32_MAX ? UINT32_MAX:uint32_t(elapsed);
        out.timing=*this;
        s.ready=out.valid() && intact() && PXIeWaiting(finished.page)==out.ticket &&
            PXIeReleased(finished.page)==out.ticket;
    }
};
} // namespace topaz::analog::jointBurst
