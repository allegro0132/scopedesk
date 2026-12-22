#pragma once
#include "TomicPassive.hpp"
#include "TomicCoupled.hpp"
#include "TomicListenerFront.hpp"

// Shared hardware reference from a fixed input. Neither card receives
// a host trigger command. A is the only possible line driver. The CPU
// tickets coordinate the two controllers and never carry sample data.
namespace topaz::analog::jointInput {
namespace fast=fullRate;
namespace link=dma::link;
constexpr uint32_t captured=PXIeJointInputMarker,expired=PXIeJointInputExpired;
constexpr uint64_t tag=uint64_t(PXIeJointInputTag)<<40;
constexpr unsigned tickets=5;
constexpr uint64_t fourTag=uint64_t(PXIeJointFourTag)<<40;
static_assert(fourTag>tag+(uint64_t(19)<<40));
static_assert(PXIeJointInputEightTag>PXIeJointFourTag+19 && PXIeJointInputSixteenTag>PXIeJointInputEightTag+19);
constexpr unsigned requestTag(unsigned slots) {
    return slots==2 ? PXIeJointInputTag:slots==4 ? PXIeJointFourTag:
           slots==8 ? PXIeJointInputEightTag:slots==16 ? PXIeJointInputSixteenTag:0;
}
constexpr unsigned success(unsigned slots) {
    return slots==2 ? captured:slots==4 ? unsigned(PXIeJointFourMarker):
           slots==8 ? unsigned(PXIeJointInputEightMarker):slots==16 ? unsigned(PXIeJointInputSixteenMarker):0u;
}
constexpr unsigned failure(unsigned slots) {
    return slots==2 ? expired:slots==4 ? unsigned(PXIeJointFourExpired):
           slots==8 ? unsigned(PXIeJointInputEightExpired):slots==16 ? unsigned(PXIeJointInputSixteenExpired):0u;
}
constexpr bool valid(record::Origin origin,record::Holdoff holdoff,unsigned slots,unsigned window=0) {
    return record::jointWindow(window) && origin.joint() && holdoff.joint() && holdoff.valid(slots,window) &&
        (slots==2 || (slots==4 && PXIeStampAPI>=0x516000c4u) ||
         ((slots==8 || slots==16) && PXIeStampAPI>=0x51600104u));
}
static_assert((tickets+1)*sizeof(PXIeBarrier)<=PXIeBarrierBytes);
struct Request {
    uint64_t value;
    unsigned slots=2;
    uint32_t selection() const {return uint32_t(value>>40)-requestTag(slots);}
    unsigned window() const {return selection()/PXIeJointWindowUnit;}
    record::Origin origin() const {return {selection()&3};}
    record::Holdoff holdoff() const {return {(selection()%PXIeJointWindowUnit)>>2};}
    uint32_t key() const { return uint32_t(value>>8); }
    uint32_t listenerKey() const {return key()&0x7fffffffu;}
    bool acceptsListener() const {
        PXIeTomicPosition p{};
        return !key() || ((key()>>28)==8 && pxieTomicListenerSetting(listenerKey(),PXIeStampAPI,&p));
    }
    bool accepts(bool sender) const {
        return valid(origin(),holdoff(),slots,window()) && ((value&255)==(sender?2:3)) &&
            (sender ? pxieInputKeyValid(key(),PXIeStampAPI)!=0 : acceptsListener());
    }
};
inline bool fresh(PXIeBarrier *p,record::Origin origin={},record::Holdoff holdoff={},unsigned slots=2,unsigned window=0) {
    if (!p || !valid(origin,holdoff,slots,window)) return false;
    for (unsigned i=0;i<tickets+bool(origin.code || PXIeStampAPI>=0x516000adu);++i) if (!cross::Barrier{p+i}.fresh()) return false;
    return true;
}
inline bool notice(PXIeBarrier *p,uint64_t value) {
    uint64_t zero=0;
    return value && value!=UINT64_MAX && p && !PXIeReleased(p) &&
        __atomic_compare_exchange_n(&p->waiting,&zero,value,0,__ATOMIC_RELEASE,__ATOMIC_RELAXED);
}

// Longer and non-default two-slot requests publish a receipt before the first handoff.
// Never read a position or a count from the CPU page into the controller.
inline uint64_t expected(record::Origin origin,record::Holdoff holdoff={},unsigned slots=2,unsigned window=0) {
    return dma::pair(PXIeStampAPI,record::timedMarker(holdoff.tag(origin.marker(success(slots))),window));
}
inline bool agrees(PXIeBarrier *p,record::Origin origin,record::Holdoff holdoff={},unsigned slots=2,unsigned window=0) {
    if (!p || !valid(origin,holdoff,slots,window)) return false;
    // At v178 an unexpected notice is also an error for the default.
    if (slots==2 && !origin.code && !holdoff.code && !window)
        return PXIeStampAPI<0x516000adu || cross::Barrier{p+tickets}.fresh();
    return !PXIeReleased(p+tickets) && PXIeWaiting(p+tickets)==expected(origin,holdoff,slots,window);
}

// A announces readiness before ARM. B must already be listening by the
// time A arms. An edge observed before TX enable invalidates the attempt.
template<unsigned slots>
struct Forward : coupled::Handoff {
    static_assert(slots==2 || slots==4 || slots==8 || slots==16);
    PXIeBarrier *count=nullptr;
    uint64_t firstRaw=0,armOrigin=0,firstWait=0,observed=0;
    uint32_t atWait=0;
    // Only an expiry uses the count word as a two-way CPU ticket. The
    // listener must be idle before the line is released. A late or invalid
    // acknowledgement leads directly to deassertion and a failed session.
    uint64_t stopAck=0;
    uint32_t stopPolls=0,beforeStopStatus=dma::missing;
    template<class Run> bool awaitStopped(Run &run) {
        auto &d=run.b;
        auto &c=d.c;
        const auto value=1+d.r.records;
        if (value>slots || !notice(count,value)) return false;
        while (stopPolls<80) {
            ++stopPolls;
            if (!agrees(armed.page,run.out.origin,run.out.wait.holdoff,slots,run.out.wait.window) || !c.available() ||
                !d.serial.command(2) || !returned.fresh() || PXIeWaiting(count)!=value ||
                PXIeWaiting(armed.page)!=startTicket || PXIeReleased(armed.page)!=startTicket) return false;
            const auto ack=PXIeReleased(count);
            const auto now=c.timer.nowUS();
            if (now<observed || observed<requested || now-observed>=8000 || now-requested>=run.out.wait.deadline()+8000)
                return false;
            if (ack) {
                if (ack!=value) return false;
                stopAck=now;
                return true;
            }
            c.timer.delayUS(100);
        }
        return false;
    }
    template<class Run> bool sample(Run &run) {
        auto &d=run.b;
        auto &r=d.r;
        auto &c=d.c;
        armOrigin=d.epoch;
        if (!agrees(armed.page,run.out.origin,run.out.wait.holdoff,slots,run.out.wait.window)) return r.fail(Error::context);
        if (drive) return !PXIeReleased(count) && !PXIeWaiting(count) &&
            PXIeReleased(armed.page)==startTicket && PXIeWaiting(armed.page)==startTicket && returned.fresh();
        if (r.state==3) return true;
        uint64_t records=0;
        uint32_t tx=dma::missing;
        if (!selected || r.state!=5 || !r.polls || !d.serial.command(2) ||
            !c.counts(firstRaw,records) || records || firstRaw<64 || firstRaw%8 ||
            firstRaw>=PXIeCrossStride-PXIeStreamGuard || !c.get(trigger::tx,tx) || tx ||
            !returned.fresh() || !cross::Barrier{count}.fresh()) return false;
        firstWait=c.timer.nowUS();
        atWait=r.polls;
        if (firstWait<armOrigin || firstWait-armOrigin>=passive::deadlineUS) return false;
        requested=c.timer.nowUS();
        // A failed status read still requires a best-effort deassertion.
        drive=true;
        return c.put(trigger::tx,cross::enabled) && c.get(trigger::tx,enableRead) &&
            (!enableRead || enableRead==cross::enabled);
    }
    template<class Run> bool acquire(Run &run) {
        auto &d=run.b;
        auto &r=d.r;
        auto &c=d.c;
        auto &e=d.e;
        if (!fresh() || !cross::Barrier{count}.fresh() || count==armed.page || count==returned.page ||
            r.rearmed || e.previousReceiver || !e.before.safe() || e.before.route ||
            e.active.output || !d.serial.command(2)) return r.fail(Error::context);
        start=c.timer.nowUS();
        if (!c.put(trigger::rx,coupled::routedRX)) return false;
        selected=true;
        const bool listening=wait(d,armed) && returned.fresh() && cross::Barrier{count}.fresh();
        const bool done=listening && agrees(armed.page,run.out.origin,run.out.wait.holdoff,slots,run.out.wait.window) && run.observe();
        armOrigin=d.epoch;
        observed=c.timer.nowUS();
        beforeStopStatus=r.status;
        const bool waiting=!done && run.out.expired && drive && atWait && r.error==Error::none;
        const bool parked=waiting && awaitStopped(run);
        // Always deassert on a failed count exchange. In particular, never
        // wait for a second ticket, or change the count, after cancellation.
        if (!remove(d)) return r.fail(Error::restore);
        // A only requests DMA after B's independently checked preview.
        // The expiry path also goes through this exchange with zero credit.
        if ((!done && !run.out.expired) || done==run.out.expired || r.error!=Error::none ||
            !drive || !atWait || r.records>slots || done!=(r.records==slots) ||
            !(done ? notice(count,slots+1):parked) || !wait(d,returned) || !agrees(armed.page,run.out.origin,run.out.wait.holdoff,slots,run.out.wait.window)) return r.fail(Error::context);
        end=c.timer.nowUS();
        if (!valid() || armOrigin<armed.confirmed || firstWait<armOrigin+run.out.armUS ||
            firstWait>requested || requested>observed || observed>released ||
            released-requested>=run.out.wait.deadline()+10000 || PXIeWaiting(count)!=1+r.records ||
            PXIeReleased(count)!=(done ? 0:1+r.records) ||
            (!done && (!stopAck || stopAck<observed || stopAck>released || !stopPolls)) ||
            PXIeWaiting(armed.page)!=startTicket || PXIeReleased(armed.page)!=startTicket ||
            PXIeWaiting(returned.page)!=finishTicket || PXIeReleased(returned.page)!=finishTicket)
            return r.fail(Error::context);
        return done;
    }
    uint64_t startTicket=0,finishTicket=0;
    template<class D> bool wait(D &d,cross::Barrier &b) {
        if (!coupled::Handoff::wait(d,b)) return false;
        auto &ticket=(&b==&armed) ? startTicket:finishTicket;
        ticket=PXIeWaiting(b.page);
        return ticket && ticket<=b.opened && ticket==PXIeReleased(b.page) &&
            b.confirmed>=ticket && b.confirmed-ticket<coupled::handoffUS;
    }
};
using Sender=Forward<2>;
template<class PCI,class Timer,unsigned slots=2>
using Source=passive::Transfer<PCI,Timer,Forward<slots>,slots>;

// B records the hardware slots with no TDC and no pulse command.
// Sampling state 5 proves the first pretrigger buffer is ready. We do
// not require observing every short-lived state of later slots.
struct Observation {
    uint64_t waiting=0,firstRaw=0,noticed=0,latched=0;
    uint64_t stopIssued=0,stopChecked=0;
    uint32_t atWait=0,atDone=0,status=0,load=0;
    // The original two-reference trace fits eight transitions. A four
    // slot arm can legitimately go through 3,5,6 four times before 10.
    // Carry the rest in reserved words of the new header only.
    uint32_t extraCount=0,extra[4*16-8]{};
    template<unsigned slots,class Report> bool observe(Report &r) {
        if (slots==2 || r.changes<8) { r.observe(); return true; }
        const auto previous=extraCount ? extra[extraCount-1]:r.history[7];
        if ((previous&255)==r.state) return true;
        if (extraCount>=4*slots-8) return r.fail(Error::state);
        extra[extraCount++]=(r.polls<<8)|r.state;
        return true;
    }
    bool timeout=false;
    record::Origin origin{};
    record::Holdoff holdoff{};
    unsigned window=0;
    passive::Wait duration() const {
        passive::Wait w{};
        w.window=window;
        w.holdoff=holdoff;
        return w;
    }
    template<unsigned slots> bool valid(const cross::Evidence &e,const dma::EventBatch<slots> &d) const {
        static_assert(slots==2 || slots==4 || slots==8 || slots==16);
        const auto &b=d.bus;
        const auto &r=e.control;
        if (!jointInput::valid(origin,holdoff,slots,window) || !e.attempted || e.source || !e.timed || !e.announced || !e.changed || e.stage!=9 ||
            e.driveRequested || e.releaseIssued || e.outputOn || e.outputOff || e.enableRead!=dma::missing ||
            !e.before.safe() || e.before.route || !e.active.matches(e.before) || !e.after.restored(e.before) ||
            !e.epoch || e.epoch>e.armed || e.armed>waiting || waiting>noticed || noticed>latched ||
            noticed-e.armed>=duration().deadline()+60000 ||
            latched>e.barrierOpen || e.barrierOpen>e.barrierConfirmed || e.barrierConfirmed>e.finishedAt ||
            e.barrierConfirmed-e.barrierOpen>=coupled::handoffUS ||
            !e.barrierPolls || e.barrierPolls>PXIeBarrierMaxPolls ||
            !firstRaw || firstRaw<64 || firstRaw%8 || firstRaw>=PXIeCrossStride-PXIeStreamGuard ||
            !atWait || atWait>atDone || atDone!=r.polls || atDone>220 || !(r.seen&32) ||
            !r.attempted || !r.finished || r.error!=Error::none || r.before!=1 || !r.state ||
            r.initialRaw || r.initialRecords || r.ratio!=1 || r.finalState!=1 || r.rearmed ||
            r.pulses() || r.emitted || r.routeTrace!=15 || r.sources!=4 || r.biasTrace ||
            r.stoppedMask!=link::all || r.afterMask!=link::all || !r.status || r.status>65535 ||
            !status || status>65535 || ((r.status|status)&0x100) ||
            (load && (!record::inputMatches(status,load) || r.status!=status)) ||
            r.finalControl!=r.oldControl || r.finalEvent!=r.oldEvent || r.elapsed>=350000 ||
            e.finishedAt-e.epoch!=r.elapsed || !d.deferred || d.preArmCredit ||
            d.previousReference || d.repeatedAnalog || d.repeatedLocal ||
            d.drainError || d.primed || !d.resetPolls || !(d.flags&dma::Stamp::resetOK) ||
            !(d.flags&dma::Stamp::restored) || !link::stampIdle(d.streamEnd) ||
            d.oldMemory!=0xd3 || d.finalMemory!=d.oldMemory || !d.route.verified() ||
            !d.deferredBaseline(d.preArmCount) || d.baselineChecks!=2 || d.afterReadout() ||
            !b.finished || (b.flags&link::retained) || !(b.flags&link::restored) ||
            b.isolated!=link::all || b.prepared!=3 || b.completed!=3) return false;
        if (timeout) return latched<=stopIssued && stopIssued<=stopChecked && stopChecked<=e.barrierOpen &&
            !e.masterRequested && !e.masterStart && !e.masterReleased &&
            r.flags==sense::quietFlags && (r.state==3 || r.state==5 || r.state==6) &&
            !(r.seen&~0x68u) && r.raw>=64 && r.raw<duration().cursorBound() && !(r.raw%8) &&
            (!r.afterRaw || (r.afterRaw>=r.raw && r.afterRaw<duration().cursorBound() && !(r.afterRaw%8))) &&
            r.records<slots && r.afterRecords==r.records && !d.controllerHeld && d.zeroCreditChecks==3 &&
            d.flags==(dma::Stamp::setup|dma::Stamp::resetOK|dma::Stamp::restored) &&
            !d.hostEndUS && d.hostBeginUS && b.fault==link::Fault::prerequisite &&
            b.failedAt==link::Phase::configure && b.flags==(link::restored|link::intact) &&
            !b.masterUS && b.count==UINT64_MAX && !d.observed && !d.changed && !d.tags;

        if (stopIssued || stopChecked || !e.masterRequested || e.masterStart<e.barrierConfirmed || e.masterReleased<e.masterStart ||
            e.masterReleased>e.finishedAt || e.masterReleased-e.masterStart<b.masterUS ||
            !r.slotReady<slots>(load) || r.flags!=record::success || r.state!=10 || !(r.seen&1024) ||
            (r.seen&~0x468u) || !record::inputMatches(status,load) || r.status!=status ||
            !d.controllerHeld || d.statusAtCompletion!=status || d.zeroCreditChecks!=4 ||
            !d.ok() || d.observed!=32*slots || d.left!=8*(slots+1) || d.tags!=0x9c || d.changed!=4*slots) return false;
        auto bounded=[&](const auto &a,const auto &z) {
            return firstRaw<a.written && firstRaw-64<=(a.reference-a.start)*64 &&
                z.reference-a.start+origin.trail()<=(latched-e.armed)*(slots==16 || window ? 157:200)+512;
        };
        fast::Segmented<slots,false> rx{};
        if (!rx.template parse<true,false,false,true>(d.events,d.changed,{},origin,nullptr,window)) return false;
        for (unsigned i=1;i<slots;++i)
            if (rx.at(i)->reference-rx.at(i-1)->reference+1<holdoff.ticks()) return false;
        return bounded(*rx.at(0),*rx.at(slots-1));
    }
};

template<class PCI,class Timer,unsigned slots=2>
struct Listen final : dma::EventBatch<slots> {
    using Base=dma::EventBatch<slots>;
    using Base::deferred;
    using Base::inspect;
    using Base::eventOld;
    using Base::timingOld;
    using Base::prepareStream;
    using Base::queueEarly;
    using Base::hostBeginUS;
    using Base::hostEndUS;
    using Base::confirmComplete;
    using Base::statusAtCompletion;
    using Base::stream;
    using Base::remaining;
    using Base::transferMask;
    using Base::running;
    using Base::preArmCount;
    using Base::route;
    using Base::controllerHeld;
    using Base::zeroCreditChecks;
    using Base::baselineChecks;
    using Base::preArmCredit;
    using Base::grant;
    using Base::collect;
    using Base::begin;
    using Base::bus;
    cross::Burst<false,PCI,Timer,true,slots> b;
    Observation &obs;
    PXIeBarrier *signal;
    bool entered=false,cleaned=false,safeExit=false;
    Listen(PCI *p,uint8_t bar,Timer &t,uint32_t *online,cross::Evidence &e,Observation &o,PXIeBarrier *handoff):
        b(p,bar,t,e,online),obs(o),signal(handoff) { deferred=true; }

    bool observe() {
        auto &c=b.c;
        auto &e=b.e;
        auto &r=b.r;
        bool full=false;
        unsigned cycles=0;
        while (++cycles<=220 && c.timer.nowUS()-e.armed<obs.duration().deadline()+60000) {
            if (!agrees(signal,obs.origin,obs.holdoff,slots,obs.window) || !b.command(2) || !c.available() || PXIeReleased(signal+1) || PXIeWaiting(signal+1) ||
                PXIeWaiting(signal+4) || PXIeReleased(signal+4)) return r.fail(Error::context);
            const auto ack=PXIeReleased(signal);
            if (PXIeWaiting(signal)!=obs.waiting || (ack && ack!=obs.waiting)) return r.fail(Error::context);
            if (!full) {
                if (!c.put(0x20184,0x28) || !c.get(0x201a0,r.state) ||
                    (r.state!=10 && !c.put(0x20184,8))) return false;
                if (r.state!=3 && r.state!=5 && r.state!=6 && r.state!=10) return r.fail(Error::state);
                if (!r.polls++) r.first=r.state;
                r.seen|=1u<<r.state;
                if (!obs.observe<slots>(r)) return false;
                if (!obs.waiting && r.state!=3) {
                    uint64_t done=0;
                    if (r.state!=5 || !c.counts(obs.firstRaw,done) || done || obs.firstRaw<64 ||
                        obs.firstRaw%8 || obs.firstRaw>=PXIeCrossStride-PXIeStreamGuard) return r.fail(Error::count);
                    obs.atWait=r.polls;
                    obs.waiting=c.timer.nowUS();
                    if (!notice(signal,obs.waiting)) return r.fail(Error::context);
                    e.announced=true;
                }
                full=r.state==10;
            }
            if (ack) {
                obs.noticed=c.timer.nowUS();
                if (obs.noticed-e.armed>=obs.duration().deadline()+60000) return r.fail(Error::timeout);
                if (!obs.waiting || !b.observeCounts() || !c.get(0x201f8,r.status) || !r.status ||
                    r.status>65535 || (r.status&0x100) ||
                    (obs.load && !record::inputMatches(r.status,obs.load))) return r.fail(Error::status);
                obs.latched=c.timer.nowUS();
                obs.atDone=r.polls;
                obs.status=r.status;
                if (full) {
                    if (r.raw || r.records!=slots || !record::inputMatches(r.status,obs.load) ||
                        !obs.duration().fitsElapsed(slots,uint32_t(obs.latched-e.armed))) return r.fail(Error::count);
                    r.flags|=record::complete;
                } else {
                    if (r.records>=slots || r.raw<64 || r.raw>=obs.duration().cursorBound() || r.raw%8)
                        return r.fail(Error::count);
                    obs.timeout=true;
                }
                return true;
            }
            // Keep the initial listening handshake fast. Only slow down
            // the steady polling once the readiness ticket is visible.
            c.timer.delayUS(obs.waiting ? obs.duration().period():passive::periodUS);
        }
        return r.fail(Error::timeout);
    }
    // Check the stopped hardware count and termination before publishing
    // the listener's partial count. Never convert a mismatch to an expiry.
    bool stopPartial() {
        auto &r=b.r;
        auto &c=b.c;
        if (!obs.timeout || !c.pending || c.stopping || obs.stopIssued ||
            (r.flags&(record::complete|record::stopped))) return r.fail(Error::context);
        obs.stopIssued=c.timer.nowUS();
        if (!c.stop(r.finalState,false)) return false;
        r.flags|=record::stopped;
        if (!c.get(0x201f8,r.status) || !c.counts(r.afterRaw,r.afterRecords)) return false;
        if (!r.status || r.status>65535 || (r.status&0x100) ||
            (obs.load && !record::inputMatches(r.status,obs.load))) return r.fail(Error::status);
        if (r.records!=r.afterRecords) return r.fail(Error::count);
        obs.stopChecked=c.timer.nowUS();
        return true;
    }
    template<class IO> bool configure(IO &io) {
        auto &e=b.e;
        auto &r=b.r;
        if (entered || !r.attempted || r.finished || !io.command(2) || !inspect(io)) return false;
        entered=true;
        if (!agrees(signal,obs.origin,obs.holdoff,slots,obs.window) || !b.selectInput(obs.origin) || r.oldEvent!=eventOld || r.oldControl!=timingOld || !io.command(2) ||
            !prepareStream(io) || !queueEarly(io)) return false;
        hostBeginUS=io.timer.nowUS();
        if (!agrees(signal,obs.origin,obs.holdoff,slots,obs.window) || !b.startCapture() || !observe()) return false;
        if (!obs.timeout && (!confirmComplete(io) || !record::inputMatches(statusAtCompletion,obs.load))) return r.fail(Error::count);
        if (obs.timeout && !stopPartial()) return false;
        const auto count=r.records+1;
        if (!notice(signal+4,count)) return r.fail(Error::context);
        cross::Barrier release{signal+1};
        if (!release.wait(obs.waiting,io.timer,[&] {
            return agrees(signal,obs.origin,obs.holdoff,slots,obs.window) && io.backend.online() && b.c.available() && io.command(2) &&
                PXIeWaiting(signal)==obs.waiting && PXIeReleased(signal)==obs.waiting &&
                PXIeWaiting(signal+4)==count && !PXIeReleased(signal+4) &&
                io.timer.nowUS()-obs.latched<coupled::handoffUS;
        })) return r.fail(Error::timeout);
        e.barrierOpen=release.opened;
        e.barrierConfirmed=release.confirmed;
        e.barrierPolls=release.polls;
        if (obs.timeout) return false;
        uint32_t leftNow=0,mode=0,busMode=0,op=0;
        uint64_t cursor=0;
        return (io.command(2) && io.get(remaining,leftNow) && !leftNow &&
            io.get(stream,mode) && (mode&transferMask)==running &&
            io.get(0xa4,busMode) && busMode==link::originalMode && io.get(0x2258,op) && (op&3)==2 &&
            io.readAddress(0x22a0,cursor) && cursor==preArmCount && route.check(io)) || r.fail(Error::unsafe);
    }
    template<class IO> bool transfer(IO &io) {
        b.e.masterStart=io.masterStart;
        if (!agrees(signal,obs.origin,obs.holdoff,slots,obs.window) || obs.timeout || !entered || !controllerHeld || zeroCreditChecks!=4 || baselineChecks!=2 ||
            preArmCredit || !b.c.pending || !(b.r.flags&record::complete) ||
            b.r.flags&record::stopped || !io.command(6) || !grant(io) || !collect(io)) return false;
        hostEndUS=io.timer.nowUS();
        return true;
    }
    template<class IO> bool restore(IO &io) {
        auto &r=b.r;
        auto &c=b.c;
        if (!io.command(2) || !io.backend.online() || c.lost || bus.fault==link::Fault::disconnect) return false;
        if (bus.flags&link::disabled) b.e.masterReleased=io.timer.nowUS();
        if (entered && !cleaned) {
            cleaned=true;
            b.restoreInput(controllerHeld,obs.load);
            if (obs.timeout && r.error==Error::none && (r.flags&record::stopped)) b.e.stage=9;
        }
        if (c.lost || !io.backend.online()) return false;
        safeExit=Base::restore(io);
        return safeExit;
    }
    template<class Backend> void run(Backend &pool) {
        auto &e=b.e;
        auto &r=b.r;
        if (e.attempted || !r.begin() || !begin()) return;
        e.attempted=e.timed=true;
        b.c.start=e.epoch=b.c.timer.nowUS();
        link::Test transfer(b.c.pci,b.c.bar,b.c.timer,pool,bus,this);
        transfer.run(signal && cross::Barrier{signal}.fresh() && cross::Barrier{signal+1}.fresh() &&
            cross::Barrier{signal+4}.fresh() && b.c.available());
        e.masterRequested=(bus.flags&link::requested)!=0;
        if (!entered || !safeExit || !cleaned) r.fail(Error::cleanup);
        if (bus.flags&link::restored) r.flags|=record::restored;
        else r.fail(Error::restore);
        r.finished=true;
        r.stage=record::Stage::final;
        e.finishedAt=b.c.timer.nowUS();
        const auto elapsed=e.finishedAt-b.c.start;
        r.elapsed=elapsed>UINT32_MAX ? UINT32_MAX:uint32_t(elapsed);
        e.ready=obs.valid(e,*this) && b.command(0);
        if (!e.ready) r.fail(Error::context);
    }
};

} // namespace topaz::analog::jointInput
