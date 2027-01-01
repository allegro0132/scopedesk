#pragma once
#include "../Topaz/TopazAnalog.hpp"
#include "../Trigger/TriggerPath.hpp"
#include "TomicFrontIO.hpp"

// Only the start and arm commands are immediate. No software REF or PXI
// output. Optional Live routes must be applied and released on each arm.
namespace topaz::analog {
constexpr uint32_t analogClock = PXIeClockControl | 0x100;
constexpr uint32_t analogRx = 0x200148, analogMux = 0x6000f;
// The analog receiver is a live status port. The exact idle value was
// recorded on both boards after restoring the selection on v98-v101.
// It is never written to the device, and cannot authorize a cold request.
constexpr uint32_t analogIdleRX=0x3c076;
inline bool idleReceiver(const trigger::Selection &s) {
    return !s.output && !s.route && s.input==analogIdleRX;
}
constexpr unsigned checkpoints = PXIeEdgeCheckpoints;
static_assert(checkpoints==10);
constexpr uint32_t expectedDone[checkpoints] = {0,0,0,1,1,1,1,1,1,2};
constexpr uint32_t expectedState[checkpoints] = {5,5,5,5,5,5,5,5,5,10};

struct Point {
    uint32_t state=0, status=0, us=0;
    uint64_t raw=UINT64_MAX, done=UINT64_MAX;
    template<bool fast=false> bool ok(unsigned i) const {
        // At full rate a single bias wait may span several entire
        // slots. Keep the unwrapped counter until the event cross-check.
        constexpr uint64_t ceiling=fast ? 16ull*PXIeCrossStride:PXIeStreamStride-PXIeStreamGuard;
        return i<checkpoints && state==expectedState[i] && done==expectedDone[i] &&
            !(status&0x100) && us<300000 &&
            (done==2 ? raw==0 && status==0xc03 : raw>=64 && raw<ceiling);
    }
};
struct FullTrigger {
    uint64_t key;
    explicit constexpr FullTrigger(uint64_t value):key(value) {}
    static constexpr FullTrigger standard(bool second) { return FullTrigger(second ? 36:33); }
    bool decode(PXIeTomicEdgeChoice &choice) const { return pxieTomicEdgeChoice(key,&choice); }
};
template<bool fast> struct EdgeState {
    static constexpr uint32_t rate=fast ? PXIeCrossDivisor:PXIeStreamDivisor;
    record::Result control;
    Profile profile;
    PXIeTomicTDC bounds{};
    FrontIO io{};
    trigger::Selection before,active,after;
    uint32_t previousReceiver=0;
    bool admissibleRoute() const {
        if (control.resumedJointSteps)
            return fast && control.rearmed && previousReceiver==analogIdleRX && before.jointIdle();
        if (previousReceiver && (!fast || !control.rearmed || previousReceiver!=analogIdleRX)) return false;
        return before.safe() || (previousReceiver==analogIdleRX && idleReceiver(before));
    }
    Point point[checkpoints]{};
    uint32_t reverse[3]{};
    uint32_t selection=0, channel=0, stage=0, taken=0, serialWrites=0, commands=0, waitUS=0;
    uint32_t clockBefore=0, clockActive=0, clockAfter=0;
    // Commands issued by mux(), distinct from the live receiver and
    // the route readback. Neither readback is used to synthesize a write.
    uint32_t issuedRX=0, issuedMux=0;
    bool fixedSelection() const {
        return route && issuedRX==io.rx() && issuedMux==analogMux &&
               !before.route && !active.output && io.active(active.input) &&
               (active.route==issuedMux || active.route==before.route);
    }
    bool fixedRoute() const {return fixedSelection() && !after.route && !after.output;}
    bool rising=false, route=false, source=false, clock=false, returned=false;
    // Move back in four strictly monotone steps. A single large DAC
    // transition completed a second record in v95 and v96. Keep the
    // active threshold unchanged, and require an armed slot after EACH
    // step. These are fixed internal excursions, not user offset values.
    bool planReverse(const calibration::Result &cal,bool widePilot=false) {
        if (widePilot && (channel!=1 || !rising || selection!=34 ||
                          profile.key()!=PXIeWidePilotFront)) return false;
        if (channel>=2 || !cal.ok() || !profile.word()) return false;
        const auto begin=profile.bias[channel][rising ? up:down];
        const auto end=profile.bias[channel][rising ? down:up];
        // On both measured boards, +55 mV at 2 Vpp is below DAC
        // midscale but above every selected level. Isolate the carry
        // transition from crossing the requested level on the return.
        // Check all four returns with the same comparator pair in place.
        constexpr double established[]={0.0625,-0.025,-0.0875};
        constexpr double five[]={0.05,-0.0125,-0.075};
        constexpr double two[]={0.0275,-0.025,-0.075};
        // v302 counted the last slot on the second return step. Move
        // through the A1 midscale carry before crossing zero. The first
        // three targets remain at least 23 mV above the new rearm level.
        constexpr double pilot[]={0.042,0.004,-0.057};
        const auto *internal=widePilot ? pilot:
            profile.rangeMV==2000 ? two:profile.rangeMV==5000 ? five:established;
        uint32_t previous=begin;
        for (unsigned i=0;i<3;++i) {
            const double request=profile.scale()*(rising ? -internal[i]:internal[i]);
            const auto p=pxieTomicFront(cal.image,sizeof cal.image,channel,1000000,0,
                                           profile.filterMHz(),profile.rangeMV,request,rising,0);
            const auto next=p.offsetDAC;
            if (p.status!=PXIeTomicOK || p.adc!=channel*2 || p.bandMHz!=profile.bandMHz ||
                next<8192 || next>57344 || p.actualOffset<request-0.001*profile.scale() ||
                p.actualOffset>request+0.001*profile.scale() ||
                !(rising ? (previous>next && next>end) : (previous<next && next<end))) return false;
            // Limits in thousandths of the full return, allowing for
            // independent rounding of both endpoints and each step.
            if (widePilot) {
                constexpr unsigned limit[]={332,152,244,272};
                if (1000*(previous-next)>limit[i]*(begin-end+1)+1000 ||
                    (i==2 && 1000*(next-end)>limit[3]*(begin-end+1)+1000)) return false;
            }
            if (profile.rangeMV==2000 || profile.rangeMV==5000) {
                constexpr unsigned bound2[]={390,210,200,200};
                constexpr unsigned bound5[]={300,250,250,200};
                const auto *limit=profile.rangeMV==2000 ? bound2:bound5;
                const auto step=rising ? previous-next : next-previous;
                const auto distance=rising ? begin-end : end-begin;
                if (1000*step>limit[i]*(distance+1)+1000) return false;
                if (i==2 && 1000*(rising ? next-end : end-next)>limit[3]*(distance+1)+1000)
                    return false;
            }
            reverse[i]=previous=next;
        }
        return true;
    }
    bool ok() const {
        const auto &r=control;
        PXIeTomicEdgeChoice x{};
        // A legacy no-DMA self-check still uses its fixed card role.
        // All DMA captures bind the selected input and slope to the key.
        if ((fast || selection) && (!pxieTomicEdgeChoice(selection,&x) ||
            channel!=x.input || rising!=x.rising)) return false;
        if (!r.attempted || !r.finished || r.error!=Error::none || r.flags!=record::success ||
            stage!=10 || !returned || !source || !clock || !route || channel>1 ||
            !profile.accounting(true,rising,serialWrites,commands,waitUS) ||
            (r.rearmed && !fast) || !r.baselineOK() || r.initialRaw || !r.slotReady() || r.raw ||
            r.ratio!=rate || r.routeTrace!=15 || r.sources!=4 || r.emitted ||
            r.stoppedMask!=0xffff || r.afterMask!=0xffff || r.finalState!=1 ||
            !admissibleRoute() || active.output || after.output || after.route!=before.route ||
            clockBefore!=PXIeClockControl || clockActive!=analogClock ||
            clockAfter!=clockBefore || taken!=checkpoints) return false;
        for (unsigned i=0;i<checkpoints;++i) {
            const auto &v=point[i];
            if (!v.template ok<fast>(i)) return false;
            if (i) {
                const auto &prev=point[i-1];
                if (prev.us+(i==1 || i==4 ? 2000 : 30000)>v.us ||
                    (prev.done==v.done && prev.raw>=v.raw)) return false;
            }
        }
        return true;
    }
    void meta(uint64_t *v,uint64_t entry) const {
        const auto &r=control;
        v[0]=PXIeStampAPI; v[1]=entry;
        v[2]=pair(uint32_t(r.error),stage);
        v[3]=pair(r.errorAt,r.errorValue);
        v[4]=pair(packed(channel,selection),rising);
        v[5]=pair(packed(profile.low[channel],profile.cap[0]),packed(profile.high[channel],profile.cap[1]));
        v[6]=pair(serialWrites,packed(commands,profile.key()));
        v[7]=pair(waitUS,r.elapsed);
        v[8]=pair(r.reads,r.writes);
        v[9]=pair(r.flags,taken);
        v[10]=pair(r.finalState,r.status);
        v[11]=pair(r.stoppedMask,r.afterMask);
        v[12]=pair(clockBefore,clockActive);
        v[13]=pair(clockAfter,(returned?1:0)|(route?2:0)|(source?4:0)|(clock?8:0)|(ok()?16:0));
        v[14]=pair(r.readyPolls,r.polls);
        v[15]=pair(r.emitted,r.ratio);
    }
    void trace(uint64_t *v) const {
        for (unsigned i=0;i<checkpoints;++i) {
            const auto &p=point[i];
            v[4*i]=pair(p.state,p.status);
            v[4*i+1]=p.us;
            v[4*i+2]=p.raw;
            v[4*i+3]=p.done;
        }
        v+=4*checkpoints;
        v[0]=pair(before.input,before.route);
        v[1]=pair(active.input,active.route);
        v[2]=pair(after.input,after.route);
        v[3]=control.afterRaw;
        v[4]=control.afterRecords;
    }
};

using Edge=EdgeState<false>;
using FullEdge=EdgeState<true>;

// Both Start and Reference use the same source, route and hysteresis.
template<class S> bool writeLevels(S &serial,const Profile &p,unsigned channel,bool on) {
    if (channel>1) return false;
    const uint32_t low=on ? p.low[channel] : 0;
    const uint32_t high=on ? p.high[channel] : 0;
    // k3626 reads low first in memory, serializes HIGH first.
    return serial.send(0x06561701,0x180000+(high<<4)) &&
           serial.send(0x06561701,0x190000+(low<<4)) && serial.delay(500) && serial.delay(500);
}
template<class S> bool selectComparator(S &serial,const Profile &p,unsigned channel,bool rising) {
    if (channel>1 || !serial.send(selectCommand,serial.sourceBase+1+channel)) return false;
    for (unsigned i=0;i<2;++i) {
        if (!serial.routeInput(i,p,i==channel?2:1)) return false;
    }
    return serial.condition(2,cold,1) && serial.c.put(0x20e0c,rising?0x20002c:0x20002e) &&
           writeLevels(serial,p,channel,true);
}

template<class PCI,class Timer,record::Layout L=record::Layout::standard,unsigned slots=2,bool steps=false> struct Detect {
    static_assert(!steps || (L==record::Layout::shared && (slots==4 || slots==8 || slots==16)));
    static constexpr bool fast=L==record::Layout::shared;
    static_assert(fast || L==record::Layout::standard || L==record::Layout::ring);
    using State=EdgeState<fast>;
    using Capture=record::Capture<PCI,Timer,true,true,L,1000,true,slots,false,(steps && slots>4)>;
    static_assert(Capture::rate==State::rate && Capture::pre==160000 && Capture::post==170001);
    State &e;
    record::Result &r;
    Capture c;
    Serial<Capture,steps,steps ? slots:4> serial;
    uint64_t epoch=0;
    Detect(PCI *pci,uint8_t bar,Timer &timer,State &state,uint32_t *online):
        e(state),r(e.control),c{pci,bar,timer,r,online},serial{c} {}
    bool levels(bool on) {return e.io.plan.digital || writeLevels(serial,e.profile,e.channel,on);}
    bool select() {
        e.source=true;
        if (e.io.code) {
            if (!e.io.plan.digital && ((e.io.plan.bnc && !e.io.trig(serial,true)) ||
                !e.io.route(serial,e.profile,e.channel))) return false;
            return c.put(0x20e0c,e.io.mode(e.rising)) && levels(true);
        }
        return selectComparator(serial,e.profile,e.channel,e.rising);
    }
    bool releaseInputs() {
        const bool trig=e.io.touched;
        if (trig && !e.io.trig(serial,false)) return false;
        return serial.release() && (!e.source || trig || e.io.plan.digital || serial.condition(2,cold,0));
    }
    bool bias(unsigned index,bool positive) {
        return serial.input(index,e.profile.bias[index][positive?up:down],latch,index==e.channel?2:1);
    }
    bool mux() {
        // k2286 and the Tomic (41→43, 37→69→40) three-mux subset.
        e.route=true;
        if (!c.put(trigger::rx,e.io.coarse() ? e.io.edge():0) ||
            !c.put(trigger::mux,15) || !c.put(trigger::rx,e.io.rx())) return false;
        e.issuedRX=e.io.rx();
        if (!c.put(trigger::mux,analogMux)) return false;
        e.issuedMux=analogMux;
        e.clock=true;
        if (!c.put(0x20e00,e.io.clock()) || !c.get(0x20e00,e.clockActive) ||
            e.clockActive!=e.io.clock() || !e.active.read(c) || e.active.output ||
            (e.active.route!=analogMux && e.active.route!=e.before.route)) return r.fail(Error::mode);
        // The receiver port reports live status on these cards. Save it,
        // never copy its bits into another write.
        if (e.io.plan.digital) {
            trigger::Selection echo;
            if (!e.fixedSelection() || !echo.read(c) || echo.output || echo.route!=e.active.route ||
                !e.io.active(echo.input)) return r.fail(Error::mode);
        }
        return serial.identity(e.io.clock()) && e.io.enable(c);
    }
    bool observe(unsigned i) {
        if (i!=e.taken || i>=checkpoints) return r.fail(Error::context);
        auto &p=e.point[i];
        for (unsigned n=0;n<record::maxPolls;++n) {
            if (!serial.command(2) || c.timer.nowUS()-epoch>=300000) return r.fail(Error::timeout);
            ++r.polls;
            if (!c.put(0x20184,0x28) || !c.get(0x201a0,r.state) ||
                (r.state!=10 && !c.put(0x20184,8))) return false;
            if (r.polls==1) r.first=r.state;
            p.state=r.state;
            if (r.state>16) return r.fail(Error::state);
            r.observe();
            r.seen|=1u<<r.state;
            if (!i && r.state==3) { c.timer.pause(); continue; }
            if (!c.counts(p.raw,p.done) || !c.get(0x201f8,p.status)) return false;
            p.us=uint32_t(c.timer.nowUS()-epoch);
            ++e.taken;
            if (p.state!=expectedState[i]) return r.fail(Error::state);
            if (!p.template ok<fast>(i)) return r.fail(Error::count);
            if (i && p.done==e.point[i-1].done && p.raw<=e.point[i-1].raw) return r.fail(Error::count);
            return true;
        }
        return r.fail(Error::timeout);
    }
    bool quiet(unsigned i) {
        const auto start=c.timer.nowUS();
        c.timer.delayUS(2000);
        return (c.timer.nowUS()-start>=2000 || r.fail(Error::timeout)) && observe(i);
    }
    bool prepare() {
        e.stage=1;
        if (!c.preflight() || !e.before.read(c) || !e.admissibleRoute() || !serial.identity() ||
            !c.get(0x20e00,e.clockBefore) || e.clockBefore!=PXIeClockControl) return r.fail(Error::unsafe);
        e.stage=2;
        if (!c.setup(true) || !serial.command(2)) return false;
        uint32_t stopped=0;
        r.stage=record::Stage::arm;
        if (!c.stop(stopped,true) || !serial.selectNormal() || !serial.enable(e.profile) || !select()) return false;
        e.stage=3;
        if (!bias(0,!e.rising) || !bias(1,!e.rising) || !mux()) return false;
        return true;
    }
    bool armAndCheckOther() {
        e.stage=4;
        epoch=c.timer.nowUS();
        if (!c.arm() || !observe(0) || !quiet(1)) return false;
        e.stage=5;
        // Negative control: cross the threshold on the unselected input.
        return bias(1-e.channel,e.rising) && observe(2);
    }
    bool selectedEdges() {
        if (e.stage!=5 || e.taken!=3 || !c.pending || r.error!=Error::none)
            return r.fail(Error::context);
        e.stage=6;
        if (!bias(e.channel,e.rising) || !observe(3) || !quiet(4)) return false;
        e.stage=7;
        // Reverse polarity must leave the second record waiting.
        for (unsigned j=0;j<3;++j)
            if (!serial.input(e.channel,e.reverse[j],latch,2) || !observe(5+j)) return false;
        if (!bias(e.channel,!e.rising) || !observe(8)) return false;
        e.stage=8;
        if (!bias(e.channel,e.rising) || !observe(9)) return false;
        r.flags|=record::complete;
        r.raw=e.point[9].raw;
        r.records=e.point[9].done;
        return true;
    }
    bool observeReferences() {
        return armAndCheckOther() && selectedEdges();
    }
    bool once() {
        return prepare() && observeReferences() && c.finishCapture();
    }
    // The record controller, event source, clock, PCI state and DMA
    // always return to idle. Only the separately owned, fixed analogue
    // inputs may survive inside one synchronous Live method.
    bool restore(bool keepInputs=false) {
        const bool exportFirst=e.io.routed;
        bool pins=false;
        c.cleanup([&](bool idle) {
            if (!exportFirst) return true;
            pins=e.io.disable(c,idle);
            return pins;
        });
        if (c.lost || !serial.command(2)) return false;
        if (!exportFirst) pins=e.io.disable(c);
        if (e.io.baseClock!=dma::expectedClock(c.timer,0)) return false;
        if (e.clock && !c.lost && !c.put(0x20e00,e.io.baseClock)) return false;
        if (!serial.selecting || !(r.flags&record::idle) || c.lost) return false;
        if (e.route && !c.put(trigger::mux,e.before.route)) return false;
        if (!c.get(0x20e00,e.clockAfter) || e.clockAfter!=e.io.baseClock ||
            !e.after.read(c) || e.after.output || e.after.route!=e.before.route) return false;
        if (keepInputs && pins) return e.source && e.clock && e.route && serial.identity() && c.health();
        if (!serial.restoreSource() || (e.source && !levels(false))) return false;
        return releaseInputs() && serial.identity() && c.health() && pins;
    }
    void run(const calibration::Result *cal,const Sweep *sweep,bool second) {
        static_assert(!fast,"Full-rate edges require deferred timestamp DMA");
        if (!r.begin()) return;
        r.finished=true;
        e.channel=second?1:0;
        e.rising=!second;
        if (!cal || !sweep || !sweep->ok() || !e.profile.resolve(*cal,e.rising,sweep->profile.key()) ||
            !e.profile.sameInputs(sweep->profile) || !e.planReverse(*cal) || !c.online) {
            r.fail(Error::context); return;
        }
        c.start=c.timer.nowUS();
        if (!c.available() || !serial.command(0)) return;
        if (serial.set(2)) {
            if (once()) e.stage=9;
            else r.fail(Error::context);
            if (!c.lost && serial.command(2)) e.returned=restore();
            if (!e.returned) r.fail(Error::cleanup);
        }
        if (serial.set(0)) r.flags|=record::restored;
        else r.fail(Error::restore);
        r.elapsed=uint32_t(c.timer.nowUS()-c.start);
        e.serialWrites=serial.writes; e.commands=serial.commands; e.waitUS=serial.spent;
        if (r.error==Error::none) {
            e.stage=10;
            if (!e.ok()) r.fail(Error::context);
        }
    }
};
} // namespace topaz::analog
