#pragma once
#include "../../Shared/Headers/TomicSense.h"
#include "TomicEdge.hpp"

// Disconnect-only qualification of the centered front end. Hold both
// offsets fixed through the armed interval. No reference pulses, DMA,
// output routing, test tones, or host-controlled register arguments.
namespace topaz::analog::sense {
constexpr uint32_t samples=PXIeSenseSamples, spacingUS=PXIeSenseSpacingUS, limitUS=PXIeSenseLimitUS;
constexpr uint32_t quietFlags=record::success & ~(record::counted|record::complete);
constexpr uint64_t highZ=1ull<<24;
static_assert((cold & preset(50) & preset(100) & preset(200) & preset(500) & preset(1000) & preset(2000) & preset(5000) & preset(10000) &
               preset(PXIeTomic20VKey) & preset(PXIeTomic50VKey) & highZ)!=0);

struct Report {
    FullEdge edge{};
    PXIeSenseChoice choice{};
    uint32_t appliedKey=0,appliedDAC[2]{};
    uint32_t comparatorKey=0,comparatorLow=0,comparatorHigh=0;
    bool configure(const calibration::Result *cal,const Sweep *sweep,uint64_t key,bool receive=false,bool automatic=false,unsigned liveLoad=0,bool record=false) {
        if (!cal || !cal->ok()) return false;
        if (liveLoad && (liveLoad>3 || key>>16 || (!record && (!automatic || edge.io.code)))) return false;
        if (automatic ? (!receive || sweep || (key&0xfff0000u)) : (!sweep || !sweep->ok())) return false;
        key|=uint64_t(liveLoad)<<26;
        const auto preset=automatic ? (record ? pxieLiveIOPreset(edge.io.code):uint32_t(PXIeRollingFront)):sweep->profile.key();
        PXIeTomicPreset cfg{};
        PXIeTomicPosition pos{};
        PXIeTomicPlan plan{};
        if ((!receive && (sweep->profile.split() || !pxieSenseKeyValid(key,PXIeStampAPI))) ||
            !pxieInputFromSweep(key,preset,PXIeStampAPI,&choice,&pos,&cfg) ||
            !pxieInputPlanForPreset(cal->image,sizeof cal->image,key,preset,&plan) ||
            !edge.profile.resolveSweep(*cal,preset,choice.rising) ||
            (automatic ? (edge.profile.split() || edge.profile.loadMask || edge.profile.acMask || edge.profile.key()!=preset) :
                         !edge.profile.sameInputs(sweep->profile))) return false;
        if (receive) {
            const uint32_t held=(uint32_t(key)&0xfff0000u)|preset;
            if (!edge.profile.heldPosition(*cal,held)) return false;
            appliedKey=held;
            comparatorKey=uint32_t(key);
            comparatorLow=plan.lowDAC;
            comparatorHigh=plan.highDAC;
            for (unsigned i=0;i<2;++i) appliedDAC[i]=edge.profile.bias[i][center];
        }
        if (plan.offsetDAC!=edge.profile.bias[choice.input][center]) return false;
        edge.selection=uint32_t(key);
        edge.channel=choice.input;
        edge.rising=choice.rising;
        if (edge.io.code) {
            auto &io=edge.io;
            if (!receive || edge.profile.key()!=pxieLiveIOPreset(io.code) || edge.profile.loadMask!=liveLoad || edge.profile.acMask ||
                !pxieLiveIOPlan(cal->image,sizeof cal->image,io.code,edge.selection,&io.plan)) return false;
            comparatorLow=plan.lowDAC=io.plan.low;
            comparatorHigh=plan.highDAC=io.plan.high;
        }
        edge.profile.low[choice.input]=plan.lowDAC;
        edge.profile.high[choice.input]=plan.highDAC;
        return true;
    }
    bool settingsMatch() const {
        const auto &p=edge.profile;
        return edge.selection && comparatorKey==edge.selection && choice.input<2 &&
            edge.channel==choice.input && edge.rising==bool(choice.rising) &&
            p.low[choice.input]==comparatorLow && p.high[choice.input]==comparatorHigh &&
            appliedKey==((edge.selection&0xfff0000u)|p.key()) &&
            p.acMask==((edge.selection>>24)&3u) && p.loadMask==(edge.selection>>26) &&
            p.bias[0][center]==appliedDAC[0] && p.bias[1][center]==appliedDAC[1];
    }
    bool accounting() const {
        // Only the two fixed offset codes and their initial values are sent.
        // The comparator and the three source routes add nine serial
        // operations, twenty-two writes and four 500 us waits.
        const auto &p=edge.profile;
        if (edge.commands<9 || edge.serialWrites<22 || edge.waitUS<2000) return false;
        const auto count=edge.commands-9;
        return p.fixedAccounting(count+4+pxieTomicLoadCount(p.loadMask),edge.serialWrites-22,
                                 count,edge.waitUS-2000);
    }
    bool ok() const {
        const auto &e=edge;
        const auto &r=e.control;
        PXIeSenseChoice x{};
        if (e.profile.acMask || e.profile.loadMask || !pxieSenseChoice(e.selection,e.profile.rangeMV,&x) || e.channel!=x.input ||
            e.rising!=x.rising || choice.levelUV!=x.levelUV ||
            choice.input!=x.input || choice.rising!=x.rising ||
            !r.attempted || !r.finished || r.error!=Error::none || r.flags!=quietFlags ||
            e.stage!=10 || !e.returned || !e.source || !e.clock || !e.route ||
            !accounting() || r.rearmed || r.initialRaw || r.initialRecords ||
            r.records || r.afterRecords || r.status&0x100 || r.state!=5 ||
            r.raw!=e.point[samples-1].raw || r.afterRaw>=PXIeCrossStride ||
            (r.afterRaw && (r.afterRaw<r.raw || r.afterRaw%8)) ||
            r.ratio!=1 || r.routeTrace!=15 || r.sources!=4 || r.emitted ||
            r.stoppedMask!=0xffff || r.afterMask!=0xffff || r.finalState!=1 ||
            !e.before.safe() || e.active.output || e.after.output || e.after.route!=e.before.route ||
            e.clockBefore!=PXIeClockControl || e.clockActive!=analogClock ||
            e.clockAfter!=e.clockBefore || e.taken!=samples || r.polls<samples ||
            r.polls>record::maxPolls+samples-1) return false;
        for (unsigned i=0;i<samples;++i) {
            const auto &p=e.point[i];
            if (p.state!=5 || p.done || p.status>65535 || p.status&0x100 || p.us>=limitUS ||
                p.raw<64 || p.raw%8 || p.raw>=PXIeCrossStride ||
                (i && (e.point[i-1].us+spacingUS>p.us || e.point[i-1].raw>=p.raw))) return false;
        }
        return true;
    }
    // Only complete records can be exported. Pack three 16-bit state
    // snapshots per word. Never truncate a higher bit from the device.
    bool encode(uint64_t *v,uint64_t entry) const {
        static_assert(PXIeSenseWords==16 && samples==6);
        if (!v || !entry || !ok()) return false;
        const auto &e=edge;
        const auto &r=e.control;
        const auto &p=e.profile;
        v[0]=PXIeStampAPI;
        v[1]=entry;
        v[2]=pair(e.selection,p.key());
        v[3]=pair(packed(p.bias[0][center],p.bias[1][center]),packed(p.low[e.channel],p.high[e.channel]));
        v[4]=pair(e.serialWrites,e.waitUS);
        v[5]=pair(r.flags,r.status);
        v[6]=pair(uint32_t(r.afterRaw),r.polls);
        v[7]=pair(e.commands,r.elapsed);
        v[14]=v[15]=0;
        for (unsigned i=0;i<samples;++i) {
            const auto &q=e.point[i];
            if (q.status>65535) return false;
            v[8+i]=pair(uint32_t(q.raw),q.us);
            v[14+i/3]|=uint64_t(q.status)<<(16*(i%3));
        }
        return true;
    }
};

// A centered trial consumes the two armed slots even when no reference
// arrived. Give new clients only cache reads and the final ID recheck.
inline bool permits(const Report *p,uint64_t selector) {
    if (!p || selector==PXIeTopazQuery) return true;
    if (!p->ok()) return false;
    return selector==PXIeSenseQuery || selector==PXIeTopazRecheck ||
        selector==PXIeTrimQuery || selector==PXIeAnalogQuery || selector==PXIeAnalogPage ||
        selector==PXIeCalibrationQuery || (selector>=PXIeCalibrationFirst &&
        selector<PXIeCalibrationFirst+PXIeCalibrationPages);
}

// Owned by one driver invocation, never by the user client. There is no
// warm state across calls, disconnects, Stop or a change of comparator.
struct HeldFront {
    Profile saved{};
    FrontIO route{};
    uint32_t key=0,channel=0;
    bool active=false;
    bool matchesView(const FullEdge &e) const {
        return active && key && key==e.selection && route.same(e.io) && channel<2 && channel==e.channel &&
            saved.key()==pxieLiveIOPreset(route.code) && !saved.loadMask && !saved.acMask && saved.sameInputs(e.profile) &&
            saved.low[channel]==e.profile.low[channel] && saved.high[channel]==e.profile.high[channel];
    }
    template<class Receiver> bool take(Receiver &b) {
        auto &s=b.serial;
        if (!matchesView(b.e) || s.selecting || s.touched || s.writes || s.uncertain ||
            s.returned || !s.identity()) return false;
        s.activePreset=saved.key();
        for (unsigned i=0;i<2;++i) {
            s.offsets[i]=saved.bias[i][center];
            s.capacitors[i]=s.targets[i]=saved.cap[i];
        }
        s.touched=3;
        s.selecting=true;
        b.e.io.touched=route.touched;
        b.e.source=true;
        active=false;
        return true;
    }
    template<class Receiver> bool keep(const Receiver &b) {
        const auto &e=b.e;
        const auto &s=b.serial;
        if (active || !e.selection || e.channel>1 || !e.fixedRoute() ||
            !idleReceiver(e.after) || e.profile.key()!=pxieLiveIOPreset(e.io.code) || e.profile.loadMask || e.profile.acMask ||
            !s.selecting || s.uncertain || s.returned || s.touched!=3 || s.activePreset!=e.profile.key() ||
            s.loadMask || s.dcLatch!=latch || s.applied || s.latchProof()) return false;
        for (unsigned i=0;i<2;++i)
            if (s.offsets[i]!=e.profile.bias[i][center] || s.capacitors[i]!=e.profile.cap[i] ||
                s.targets[i]!=e.profile.cap[i]) return false;
        if (!e.io.proof() || e.io.touched!=bool(e.io.plan.bnc)) return false;
        saved=e.profile;
        route=e.io;
        key=e.selection;
        channel=e.channel;
        active=true;
        return true;
    }
    // Release needs no ARM and cannot read a record or enable bus mastering.
    template<class PCI,class Timer>
    bool release(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online) {
        if (!active || !pci || !online || !__atomic_load_n(online,__ATOMIC_ACQUIRE)) return false;
        FullEdge e{};
        Detect<PCI,Timer,record::Layout::shared,1> b(pci,bar,timer,e,online);
        e.profile=saved; e.channel=channel; e.selection=key;
        e.io=route;
        auto &s=b.serial;
        auto &c=b.c;
        auto &r=b.r;
        if (!r.begin() || !s.command(0)) return false;
        c.start=timer.nowUS();
        c.cleaning=true; c.cleanupStart=c.start;
        bool ok=s.set(2) && s.identity() && c.health() && e.after.read(c) && idleReceiver(e.after) &&
            take(b) && s.restoreSource() && b.levels(false) && b.releaseInputs() &&
            (!e.io.code || e.io.pins(c,false)) && s.identity() && c.health() && s.returned &&
            !s.touched && !s.uncertain && !s.latchProof() && r.error==Error::none;
        const bool restored=__atomic_load_n(online,__ATOMIC_ACQUIRE) && s.set(0);
        return ok && restored && !active;
    }
};

template<class Receiver>
bool prepare(Receiver &b,record::Origin origin={},record::Holdoff holdoff={},bool series=false,unsigned window=0,
             HeldFront *held=nullptr,record::LiveDepth depth={},bool reference=false) {
    if (reference && (held || series || window!=2 || !depth.enabled() || b.e.profile.loadMask ||
        b.e.profile.acMask || b.e.io.plan.digital || b.e.io.plan.bnc)) return false;
    if ((window || depth.enabled()) && series) return false;
    auto &e=b.e;
    auto &r=b.r;
    auto &c=b.c;
    auto &s=b.serial;
    e.stage=1;
    if (!c.preflight() || !e.before.read(c) ||
        ((r.quietCursor || e.previousReceiver) ? !(idleReceiver(e.before) && e.admissibleRoute()) : !e.before.safe()) ||
        (series && !e.previousReceiver && (e.before.input!=2 || e.before.route)) ||
        !s.identity() || !e.io.preflight(c) ||
        !c.get(0x20e00,e.clockBefore) || e.clockBefore!=e.io.baseClock ||
        e.clockBefore!=dma::expectedClock(c.timer,0)) return r.fail(Error::unsafe);
    e.stage=2;
    if (!c.setup(true,origin,holdoff,window,depth) || !s.command(2)) return false;
    r.stage=record::Stage::arm;
    uint32_t stopped=0;
    if (!c.stop(stopped,true)) return false;
    if (held && held->active) {
        if (!r.handoff.fromRef || !idleReceiver(e.before) || !held->take(b) ||
            !c.put(0x20e0c,e.io.mode(e.rising))) return r.fail(Error::context);
    } else if (reference) {
        // Like the two-record local software reference, leave the TDC,
        // comparator and all outward routes off. Select the internal source
        // only after both conditioners have settled.
        if (!c.put(trigger::rx,0x18000) || !s.selectNormal() || !s.enable(e.profile) ||
            !s.identity() || !s.is(0x2024c,16)) return false;
        s.sourceBase=toneSource;
        if (!s.send(selectCommand,toneSource) || !s.delay(100) || !s.delay(500)) return false;
        for (unsigned i=0;i<2;++i)
            if (!s.command(2) || !e.active.read(c) || e.active.output || e.active.route ||
                e.active.input!=3) return r.fail(Error::mode);
    } else if (!s.selectNormal() || !s.enable(e.profile) || !b.select()) return false;
    if (!reference && !b.mux()) return false;
    for (unsigned i=0;i<2;++i)
        if (s.offsets[i]!=e.profile.bias[i][center] || s.capacitors[i]!=e.profile.cap[i])
            return r.fail(Error::context);
    return true;
}

template<class PCI,class Timer> class Check {
    using Receiver=Detect<PCI,Timer,record::Layout::shared>;
    Report &out;
    FullEdge &e;
    record::Result &r;
    Receiver b;

    bool observe(unsigned i) {
        auto &c=b.c;
        if (i!=e.taken || i>=samples) return r.fail(Error::context);
        if (i) {
            const auto start=c.timer.nowUS();
            c.timer.delayUS(spacingUS);
            if (c.timer.nowUS()-start<spacingUS) return r.fail(Error::timeout);
        }
        for (unsigned k=0;k<(i?1:record::maxPolls);++k) {
            if (!b.serial.command(2) || c.timer.nowUS()-b.epoch>=limitUS) return r.fail(Error::timeout);
            if (!c.put(0x20184,0x28) || !c.get(0x201a0,r.state) ||
                (r.state!=10 && !c.put(0x20184,8))) return false;
            if (!r.polls++) r.first=r.state;
            if (r.state!=5 && (i || r.state!=3)) return r.fail(Error::state);
            r.observe();
            r.seen|=1u<<r.state;
            if (r.state==3) { c.timer.pause(); continue; }
            auto &p=e.point[i];
            p.state=r.state;
            if (!c.counts(p.raw,p.done) || !c.get(0x201f8,p.status)) return false;
            const uint64_t elapsed=c.timer.nowUS()-b.epoch;
            if (elapsed>=limitUS || (i && elapsed<e.point[i-1].us+spacingUS)) return r.fail(Error::timeout);
            p.us=uint32_t(elapsed);
            ++e.taken;
            if (p.status>65535 || p.status&0x100) return r.fail(Error::status);
            if (p.done || p.raw<64 || p.raw%8 || p.raw>=PXIeCrossStride ||
                (i && p.raw<=e.point[i-1].raw)) return r.fail(Error::count);
            return true;
        }
        return r.fail(Error::timeout);
    }
    bool once() {
        auto &c=b.c;
        if (!prepare(b)) return false;
        e.stage=3;
        b.epoch=c.timer.nowUS();
        if (!c.arm()) return false;
        e.stage=4;
        for (unsigned i=0;i<samples;++i) if (!observe(i)) return false;
        r.raw=e.point[samples-1].raw;
        r.records=e.point[samples-1].done;
        r.stage=record::Stage::stop;
        e.stage=5;
        if (!c.stopAndCount()) return false;
        if (r.status&0x100) return r.fail(Error::status);
        if (r.afterRecords || r.afterRaw>=PXIeCrossStride ||
            (r.afterRaw && (r.afterRaw<r.raw || r.afterRaw%8))) return r.fail(Error::count);
        return true;
    }
public:
    Check(PCI *pci,uint8_t bar,Timer &timer,Report &result,uint32_t *online):
        out(result),e(result.edge),r(e.control),b(pci,bar,timer,e,online) {}
    void run(const calibration::Result *cal,const Sweep *sweep,uint64_t key) {
        if (!r.begin()) return;
        r.finished=true;
        auto &c=b.c;
        auto &s=b.serial;
        if (!c.online || !out.configure(cal,sweep,key)) {r.fail(Error::context); return;}
        c.start=c.timer.nowUS();
        if (!c.available() || !s.command(0)) return;
        if (s.set(2)) {
            if (once()) e.stage=9;
            else r.fail(Error::context);
            if (!c.lost && s.command(2)) e.returned=b.restore();
            if (!e.returned) r.fail(Error::cleanup);
        }
        if (s.set(0)) r.flags|=record::restored;
        else r.fail(Error::restore);
        r.stage=record::Stage::final;
        e.serialWrites=s.writes; e.commands=s.commands; e.waitUS=s.spent;
        const auto elapsed=c.timer.nowUS()-c.start;
        r.elapsed=elapsed>UINT32_MAX ? UINT32_MAX : uint32_t(elapsed);
        if (r.error==Error::none) {
            e.stage=10;
            if (!out.ok()) r.fail(Error::context);
        }
    }
};
} // namespace topaz::analog::sense
