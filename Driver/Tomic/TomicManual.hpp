#pragma once
#include "TomicFullBatch.hpp"
#include "../Trigger/CrossEvents.hpp"

// The standard pair holds each input fixed after setup. An explicit return test
// changes one bias after the second local reference. Neither mode uses
// the TDC, an output line or the analog comparator. No route is selectable.
namespace topaz::analog::manual {
using dma::pair;
namespace fast=fullRate;
namespace link=dma::link;
constexpr uint32_t marker=PXIeManualMarker, words=PXIeManualWords;
constexpr uint32_t quietUS=PXIeManualQuietUS,deadlineUS=PXIeManualDeadlineUS,maxPolls=112;
static_assert(PXIeCrossDivisor==1 && PXIeEventBytes==88 && PXIeStreamBias==0 &&
              PXIeStreamNormalADC && PXIeRecordSegments==2 && words==16+3*PXIeStampScalars);
constexpr bool returnKey(uint64_t key) {return key==PXIeReturnA || key==PXIeReturnB;}
constexpr bool matches(uint64_t key,uint32_t preset,bool a,bool b) {
    PXIeTomicPosition p{};
    return a!=b && ((pxieTomicLocalPosition(key,PXIeStampAPI,&p) && p.preset==preset) ||
                    (preset==2000 && key==(a ? PXIeReturnA:PXIeReturnB)));
}
// The driver creates this state only at the end of a sealed pair.
// The host supplies just the expected ordinal and a position preset.
struct Prior {
    uint32_t completed=0,receiver=0;
    uint64_t reference=0;
    bool valid() const {
        if (!completed) return !receiver && !reference;
        return completed<PXIeFullPasses && receiver==analogIdleRX &&
               reference>PXIeCrossPreTicks && reference<(uint64_t(1)<<61);
    }
    bool accepts(uint64_t token) const {
        if (!valid() || token>>32!=completed) return false;
        const auto key=uint32_t(token);
        PXIeTomicPosition position{};
        return returnKey(key) ? !completed : pxieTomicLocalPosition(key,PXIeStampAPI,&position);
    }
};
struct Return {
    uint32_t key=0,before=0,after=0,latency=0;
    unsigned slot() const {return key==PXIeReturnB ? 1:0;}
    bool resolve(const calibration::Result &table,const Profile &p,uint64_t request) {
        if (key || !returnKey(request) || p.key()!=2000 || p.bandMHz!=20 || !table.ok()) return false;
        key=uint32_t(request);
        const auto n=slot();
        const double start=n ? -0.055:0.055;
        const double stop=n ? 0.050:-0.050;
        auto code=[&](double v)->uint32_t {
            const auto r=pxieTomicFront(table.image,sizeof table.image,n,1000000,0,20,2000,v,n==1,0);
            if (r.status!=PXIeTomicOK || r.adc!=2*n || r.bandMHz!=20 ||
                !(r.actualOffset>=v-0.002 && r.actualOffset<=v+0.002) ||
                r.offsetDAC<24576 || r.offsetDAC>40960 || r.offsetDAC==mid ||
                !(p.bias[n][down]<r.offsetDAC && r.offsetDAC<p.bias[n][up])) return 0;
            return r.offsetDAC;
        };
        before=code(start);
        after=code(stop);
        const auto centerCode=p.bias[n][center];
        return before && after && centerCode!=mid &&
            (n ? before>centerCode && after<centerCode : before<centerCode && after>centerCode);
    }
};
struct Sample { uint32_t us=0,raw=0; };
constexpr unsigned requestedSlots(uint64_t request) {
    const unsigned tag=uint32_t(request>>32);
    return tag<PXIeFullPasses ? 2u:tag==PXIeLocalFourRequest ? 4u:tag==PXIeLocalEightRequest ? 8u:
           tag==PXIeLocalSixteenRequest && PXIeStampAPI>=0x516000c0u ? 16u:0u;
}
constexpr unsigned format(unsigned n) {
    return n==2 ? unsigned(marker):n==4 ? unsigned(PXIeLocalFourMarker):
           n==8 ? unsigned(PXIeLocalEightMarker):n==16 ? unsigned(PXIeLocalSixteenMarker):0u;
}
template<unsigned slots>
struct SlotReport {
    static_assert(slots==2 || slots==4 || slots==8 || slots==16);
    static constexpr unsigned times=2*slots, timingBase=12+times;
    static constexpr unsigned wordCount=timingBase+32+dma::EventBatch<slots>::traceWords;
    static constexpr uint32_t pollLimit=slots==2 ? maxPolls:slots*32+64;
    static constexpr uint32_t armedLimit=slots==2 ? deadlineUS:
        slots==16 ? unsigned(PXIeLocalSixteenLimitUS):unsigned(PXIeLocalMultiDeadlineUS);
    static constexpr uint32_t cursorLimit=2*PXIeCrossStride/slots-PXIeStreamGuard;
    static constexpr unsigned emittedMask=((1u<<slots)-1u)<<2;
    static bool accepts(uint64_t request,Prior prior) {
        if (requestedSlots(request)!=slots) return false;
        if constexpr (slots==2) return prior.accepts(request);
        return !prior.completed && !returnKey(uint32_t(request)) && prior.accepts(uint32_t(request));
    }
    Prior prior{};
    bool baseline() const {
        const auto &e=edge;
        if (!prior.valid() || e.previousReceiver!=prior.receiver ||
            e.control.rearmed!=(prior.completed!=0) || !e.admissibleRoute()) return false;
        if (prior.completed) return !change.key && idleReceiver(e.before);
        return e.before.input==2 && !e.before.route;
    }
    FullEdge edge{};
    Sample quiet[times]{};
    // A raw state 14 is neither a completed record nor an invitation to
    // pulse. Only a single observation between two of 16 slots is admitted.
    // Record at most one observation per gap. Keep this evidence
    // separate from the pulse mask and from the DMA timestamp payload.
    uint32_t state14Slots=0;
    bool recordState14() {
        if (slots!=16 || sampled<2 || sampled>=times || (sampled&1)) return false;
        const uint32_t bit=1u<<(sampled/2-1);
        if ((state14Slots&bit) || edge.control.emitted!=(((1u<<(sampled/2))-1u)<<2)) return false;
        state14Slots|=bit;
        return true;
    }
    bool validStates() const {
        const auto &r=edge.control;
        if (state14Slots && (slots!=16 || state14Slots>0x7fffu)) return false;
        const uint32_t mask=state14Slots ? (1u<<14):0;
        unsigned visits=0;
        for (auto m=state14Slots;m;m&=m-1) ++visits;
        return (r.seen&(1u<<14))==mask && !(r.seen&~(0x468u|mask)) && r.polls>=slots*3+visits;
    }
    Return change{};
    uint32_t releasedStatus=0;
    unsigned load() const {return edge.profile.loadMask;}
    bool released() const {return load() ? record::inputMatches(releasedStatus,0) : !releasedStatus;}
    uint32_t positionKey=0, latchProof=0;
    uint32_t request() const {return change.key ? change.key:positionKey;}
    uint32_t deadline() const {return armedLimit+(change.key ? unsigned(PXIeReturnSettleUS):0u);}
    dma::EventBatch<slots> timing{};
    uint32_t doneUS=0,serialAtArm=0,outputs=0,sampled=0,latchedStatus=0,routeChecks=0;
    bool configure(const calibration::Result *cal,const Sweep *sweep,uint64_t key) {
        if ((slots!=2 && (prior.completed || returnKey(key))) || !cal || !sweep || !cal->ok() || !sweep->ok() || change.key || positionKey ||
            !edge.profile.resolveSweep(*cal,sweep->profile.key()) || !edge.profile.sameInputs(sweep->profile) ||
            !(edge.profile.word(0)&(1ull<<24)) || !(edge.profile.word(1)&(1ull<<24))) return false;
        if (returnKey(key)) {
            if (!change.resolve(*cal,edge.profile,key)) return false;
        } else {
            if (!edge.profile.heldPosition(*cal,key)) return false;
            positionKey=uint32_t(key);
        }
        edge.channel=2;
        return true;
    }
    bool accounting() const {
        if (latchProof!=pxieTomicSweepProof(edge.profile.key(),PXIeStampAPI,edge.profile.acMask,edge.profile.loadMask)) return false;
        if (change.key) {
            if (!returnKey(change.key) || edge.profile.key()!=2000 || !change.before || !change.after ||
                !change.latency || change.latency>PXIeReturnLatchUS ||
                serialAtArm<7 || edge.serialWrites<14 || edge.commands<6 ||
                edge.waitUS<2*PXIeReturnSettleUS || doneUS<quiet[3].us+PXIeReturnSettleUS+change.latency) return false;
            return edge.profile.fixedAccounting(serialAtArm-7,edge.serialWrites-14,
                                                edge.commands-6,edge.waitUS-2*PXIeReturnSettleUS);
        }
        PXIeTomicPosition p{};
        return !change.before && !change.after && !change.latency &&
               pxieTomicLocalPosition(positionKey,PXIeStampAPI,&p) && p.preset==edge.profile.key() &&
               p.loadMask==edge.profile.loadMask && p.acMask==edge.profile.acMask &&
               edge.profile.fixedAccounting(serialAtArm,edge.serialWrites,edge.commands,edge.waitUS);
    }
    bool sentAll() const {
        // Each bit follows two advancing latched counters for just that
        // slot. The old transition history is bounded at eight changes.
        return edge.control.emitted==emittedMask && sampled==times &&
            (slots!=2 || edge.control.pairedReference());
    }
    bool chronology() const {
        const auto &d=timing;
        if constexpr (slots!=2) {
            using Index=fast::Segmented<slots,false>;
            if (prior.completed || change.key || !d.deferred || !d.controllerHeld || d.afterReadout() ||
                d.zeroCreditChecks!=4 || d.preArmCredit || !d.deferredBaseline(d.preArmCount) ||
                d.baselineChecks!=2 || !d.ok() || d.observed!=Index::timeBytes ||
                d.left!=d.limit-Index::timeBytes || d.tags!=0x9c || d.changed!=Index::words) return false;
            Index idx;
            if (!idx.parse(d.events,d.changed)) return false;
            for (unsigned i=0;i<slots;++i) {
                const auto &r=*idx.at(i);
                if (r.reference-r.start<quiet[2*i+1].raw/64) return false;
            }
            constexpr unsigned ticksPerUS=slots==16 ? 157:200;
            return idx.at(slots-1)->reference-idx.at(0)->start+PXIeCrossPostTicks<=uint64_t(doneUS)*ticksPerUS+512;
        } else {
            return legacyChronology(d);
        }
    }
    bool ok() const {
        const auto &e=edge;
        const auto &r=e.control;
        const auto &d=timing;
        const auto &b=d.bus;
        if (!r.attempted || !r.finished || r.error!=Error::none || r.code ||
            e.stage!=10 || !e.returned || e.channel!=2 || e.selection || e.rising ||
            e.route || e.source || e.clock || e.taken || samplesInvalid() ||
            !baseline() || e.active.output || e.active.route || e.active.input!=3 || routeChecks!=2 ||
            (prior.completed ? !idleReceiver(e.after):!e.after.restored(e.before)) || e.clockBefore!=PXIeClockControl ||
            e.clockAfter!=e.clockBefore || outputs!=slots+2 || !accounting() ||
            r.flags!=record::success || !sentAll() ||
            r.state!=10 || r.finalState!=1 || r.before!=1 || r.initialRaw || !r.baselineOK() ||
            r.raw || !released() || !record::inputMatches(latchedStatus,load()) ||
            !r.template slotReady<slots>(load()) || r.ratio!=1 || r.routeTrace!=15 || r.sources!=4 ||
            r.stoppedMask!=link::all || r.afterMask!=link::all ||
            r.oldControl!=r.finalControl || r.oldEvent!=r.finalEvent ||
            (r.first!=3 && r.first!=5) || !(r.seen&(1u<<r.first)) ||
            (r.seen&0x420)!=0x420 || !(r.seen&0x48) || !validStates() ||
            r.polls>pollLimit || doneUS>=deadline() ||
            doneUS>r.elapsed || r.elapsed>400000 ||
            uint64_t(r.elapsed)+(change.key ? PXIeReturnSettleUS:0)<uint64_t(e.waitUS)+doneUS ||
            d.hostEndUS<=d.hostBeginUS ||
            d.hostEndUS-d.hostBeginUS<doneUS || d.hostEndUS-d.hostBeginUS>r.elapsed ||
            !b.masterUS || b.masterUS>=50000 || b.masterUS>d.hostEndUS-d.hostBeginUS ||
            !record::inputMatches(d.statusAtCompletion,load()) || d.timingOld!=r.oldControl || d.eventOld!=r.oldEvent ||
            d.oldMemory!=0xd3 || d.finalMemory!=d.oldMemory || !d.route.verified()) return false;
        return chronology();
    }
    bool legacyChronology(const dma::RecordEvents &d) const {
        cross::Index index{};
        if (!cross::routedAfter(d,&index,prior.reference)) return false;
        const auto &a=index.slots[0],&z=index.slots[1];
        // Waiting for an offset to settle happens after both references.
        // It must not enlarge the admissible timestamp interval.
        const auto captureUS=doneUS-(change.key ? unsigned(PXIeReturnSettleUS):0u);
        return z.start>a.reference && z.start-a.reference>=PXIeCrossPostTicks &&
            z.reference-a.start+PXIeCrossPostTicks<=uint64_t(captureUS)*200+512 &&
            a.reference-a.start>=quiet[1].raw/64 && z.reference-z.start>=quiet[3].raw/64 &&
            a.stop>=a.reference-a.start+PXIeCrossPostTicks &&
            z.stop>=z.reference-z.start+PXIeCrossPostTicks;
    }
    bool restored() const { return edge.returned && released() && outputs==slots+2 && timing.bus.finished && (timing.bus.flags&link::restored); }
    bool samplesInvalid() const {
        if (sampled!=times || quiet[times-1].us>=armedLimit || quiet[times-1].us>=doneUS) return true;
        for (unsigned i=0;i<times;++i) {
            const auto &s=quiet[i];
            if (!s.us || s.raw<64 || s.raw%8 || s.raw>=cursorLimit ||
                (i && s.us<=quiet[i-1].us) ||
                ((i&1) && (s.us-quiet[i-1].us<quietUS || s.raw<=quiet[i-1].raw))) return true;
        }
        return false;
    }
    bool encode(uint64_t *v,uint64_t id) const {
        if (!v || !id || !ok()) return false;
        const auto &e=edge;
        const auto &p=e.profile;
        const auto &r=e.control;
        v[0]=pair(PXIeStampAPI,format(slots));
        v[1]=id;
        v[2]=pair(request(),change.key ? packed(change.before,change.after) :
                  packed(p.bias[0][center],p.bias[1][center]));
        v[3]=pair(packed(p.cap[0],p.cap[1]),e.commands);
        v[4]=pair(e.serialWrites,e.waitUS);
        v[5]=pair(r.flags,serialAtArm|(latchProof<<16));
        v[6]=pair(r.elapsed,r.status);
        v[7]=pair(r.polls,r.seen);
        v[8]=pair(r.first|(state14Slots<<16),e.active.input);
        v[9]=pair(e.after.input,outputs|(routeChecks<<4)|((load() ? releasedStatus:change.latency)<<8));
        v[10]=pair(doneUS,r.emitted|(prior.completed<<8));
        v[11]=pair(r.reads,r.writes);
        for (unsigned i=0;i<times;++i) v[12+i]=pair(quiet[i].us,quiet[i].raw);
        timing.meta(v+timingBase);
        timing.details(v+timingBase+16);
        timing.trace(v+timingBase+32);
        // Local events use eight of the eleven trace cells. Extra cells
        // are host evidence only and are never part of the DMA payload.
        if (slots==2 && prior.completed) {
            v[56]=prior.reference;
            v[57]=pair(prior.receiver,uint32_t(r.initialRecords));
        }
        return true;
    }
};

using Report=SlotReport<2>;
static_assert(Report::wordCount==PXIeManualWords && SlotReport<4>::wordCount==78 && SlotReport<8>::wordCount==106);
static_assert(SlotReport<16>::wordCount==162 && SlotReport<16>::times==32 &&
              SlotReport<16>::emittedMask==0x3fffcu && SlotReport<16>::pollLimit==576 &&
              SlotReport<16>::armedLimit==80000 && SlotReport<16>::cursorLimit==33550336);

template<class PCI,class Timer,unsigned slots=2>
struct Transfer final: dma::EventBatch<slots> {
    using Base=dma::EventBatch<slots>;
    using Result=SlotReport<slots>;
    using Base::deferred;
    using Base::inspect;
    using Base::eventOld;
    using Base::timingOld;
    using Base::prepareStream;
    using Base::queueEarly;
    using Base::hostBeginUS;
    using Base::confirmComplete;
    using Base::statusAtCompletion;
    using Base::controllerHeld;
    using Base::zeroCreditChecks;
    using Base::baselineChecks;
    using Base::preArmCredit;
    using Base::grant;
    using Base::collect;
    using Base::hostEndUS;
    using Base::bus;
    using Base::begin;
    using Base::previousReference;
    using Base::repeatedLocal;
    Detect<PCI,Timer,record::Layout::shared,slots> b;
    Result &out;
    bool entered=false,cleaned=false,safeExit=false;
    Transfer(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,Result &o):
        b(pci,bar,timer,o.edge,online),out(o) { deferred=true; }
    bool idleOutputs() {
        auto &c=b.c;
        uint32_t a=0,z=0,t=0;
        if (!b.serial.command(2) || !c.get(0x20a30,a) || !c.get(0x20a34,z) ||
            !c.get(trigger::tx,t) || a || z || t) return b.r.fail(Error::unsafe);
        ++out.outputs;
        return true;
    }
    bool prepare() {
        auto &c=b.c;
        auto &s=b.serial;
        auto &e=b.e;
        auto &r=b.r;
        e.stage=1;
        if (!c.preflight() || !e.before.read(c) || !out.baseline() || !idleOutputs() || !s.identity() ||
            !c.get(0x20e00,e.clockBefore) || e.clockBefore!=PXIeClockControl) return r.fail(Error::unsafe);
        e.stage=2;
        if (!c.setup(false) || !s.command(2)) return false;
        r.stage=record::Stage::arm;
        uint32_t idle=0;
        if (!c.stop(idle,true) || !s.selectNormal() || !s.enable(e.profile)) return false;
        // The RX read port reports state, not the 0x18000 command. Both
        // v116 and v117 observed 3 here. It does not identify a source.
        for (unsigned i=0;i<2;++i) {
            if (!s.command(2) || !e.active.read(c) || e.active.output || e.active.route ||
                e.active.input!=3) return r.fail(Error::mode);
            ++out.routeChecks;
        }
        if (!s.identity()) return r.fail(Error::mode);
        for (unsigned i=0;i<2;++i)
            if (s.offsets[i]!=e.profile.bias[i][center] || s.capacitors[i]!=e.profile.cap[i])
                return r.fail(Error::context);
        const auto &change=out.change;
        if (change.key && (!s.input(change.slot(),change.before,latch) ||
            s.offsets[change.slot()]!=change.before || !s.identity())) return false;
        out.serialAtArm=s.writes;
        return true;
    }
    bool observe() {
        auto &c=b.c;
        auto &r=b.r;
        auto &e=b.e;
        auto &timer=c.timer;
        e.stage=3;
        b.epoch=timer.nowUS();
        if (!c.arm()) return false;
        e.stage=4;
        bool advancing=false;
        uint64_t state14At=0;
        for (unsigned i=0;i<Result::pollLimit;++i) {
            if (!b.serial.command(2) || !c.put(0x20184,0x28) || !c.get(0x201a0,r.state) ||
                (r.state!=10 && !c.put(0x20184,8))) return false;
            if (r.state==14) {
                if (state14At || !out.recordState14()) return r.fail(Error::state);
            } else if (r.state!=3 && r.state!=5 && r.state!=6 && r.state!=10) return r.fail(Error::state);
            if (!r.polls++) r.first=r.state;
            r.seen|=1u<<r.state;
            r.observe();
            const auto elapsed=timer.nowUS()-b.epoch;
            const auto extra=out.change.latency ? 7u:0u;
            if (elapsed>=out.deadline() || b.serial.writes!=out.serialAtArm+extra) return r.fail(Error::timeout);
            if (state14At) {
                if (r.state==10 || elapsed<=state14At || elapsed-state14At>=quietUS) return r.fail(Error::state);
                state14At=0;
            }
            if (r.state==10) {
                if (!out.sentAll() || !c.counts(r.raw,r.records) ||
                    r.records!=slots || r.raw || !c.get(0x201f8,r.status) || !record::inputMatches(r.status,out.load()))
                    return r.fail(Error::count);
                out.latchedStatus=r.status;
                out.doneUS=uint32_t(elapsed);
                r.flags|=record::complete;
                e.stage=5;
                return true;
            }
            unsigned delay=100;
            if (r.state==14) {
                // Preserve advancing. We still need a 3 or 6 after the
                // pulse and two independent 5/counter checks in the new slot.
                if (!elapsed) return r.fail(Error::state);
                state14At=elapsed;
            } else if (r.state!=5) {
                if ((out.sampled&1) || (!out.sampled && r.state==6)) return r.fail(Error::state);
                if (out.sampled) advancing=false;
            } else if (!advancing) {
                uint64_t raw=0,done=0;
                uint32_t status=0;
                if (out.sampled>=Result::times || !c.counts(raw,done) || !c.get(0x201f8,status) ||
                    !status || (status&0x100) || (out.load() && !record::inputMatches(status,out.load())) ||
                    raw<64 || raw%8 || raw>=Result::cursorLimit ||
                    done!=out.sampled/2) return r.fail(Error::count);
                out.quiet[out.sampled++]={uint32_t(elapsed),uint32_t(raw)};
                if (out.sampled&1) delay=quietUS;
                else {
                    const auto &first=out.quiet[out.sampled-2];
                    if (elapsed<first.us+quietUS || raw<=first.raw || !idleOutputs() ||
                        timer.nowUS()-b.epoch>=Result::armedLimit) return r.fail(Error::count);
                    const auto begin=timer.nowUS();
                    if (!c.put(trigger::rx,0x14000)) return false;
                    r.emitted|=1u<<(1+out.sampled/2);
                    if (!c.put(trigger::rx,0x18000)) return false;
                    auto &x=out.change;
                    if (out.sampled==4 && x.key) {
                        uint64_t sent=0;
                        if (x.latency || timer.nowUS()-begin>=PXIeReturnLatchUS ||
                            b.serial.offsets[x.slot()]!=x.before ||
                            !b.serial.command(2) || !b.serial.input(x.slot(),x.after,latch,0,false,&sent) ||
                            b.serial.offsets[x.slot()]!=x.after || b.serial.writes!=out.serialAtArm+7 ||
                            sent<=begin || sent-begin>PXIeReturnLatchUS ||
                            timer.nowUS()-sent<PXIeReturnSettleUS) return r.fail(Error::serial);
                        x.latency=uint32_t(sent-begin);
                    }
                    advancing=true;
                }
            }
            const auto t=timer.nowUS();
            timer.delayUS(delay);
            if (timer.nowUS()-t<delay) return r.fail(Error::timeout);
        }
        return r.fail(Error::timeout);
    }
    template<class IO> bool configure(IO &io) {
        auto &r=b.r;
        if (entered || !r.attempted || r.finished || !io.command(2) || !inspect(io)) return false;
        entered=true;
        if (!prepare() || r.oldEvent!=eventOld || r.oldControl!=timingOld ||
            !io.command(2) || !prepareStream(io) || !queueEarly(io)) return false;
        hostBeginUS=io.timer.nowUS();
        return observe() && b.c.pending && b.serial.identity() &&
            confirmComplete(io) && record::inputMatches(statusAtCompletion,out.load());
    }
    template<class IO> bool transfer(IO &io) {
        if (!entered || !controllerHeld || zeroCreditChecks!=4 || baselineChecks!=2 ||
            preArmCredit || !b.c.pending || !(b.r.flags&record::complete) || b.r.flags&record::stopped ||
            b.e.stage!=5 || out.outputs!=slots+1 || out.samplesInvalid() || !io.command(6) ||
            !grant(io) || !collect(io)) return false;
        hostEndUS=io.timer.nowUS();
        return true;
    }
    template<class IO> bool restore(IO &io) {
        auto &c=b.c;
        auto &r=b.r;
        if (!io.command(2) || !io.backend.online() || c.lost || bus.fault==link::Fault::disconnect) return false;
        if (entered && !cleaned) {
            cleaned=true;
            if (controllerHeld && c.finishCapture(out.load())) b.e.stage=9;
            if (!c.lost && io.command(2)) b.e.returned=b.restore();
            if (b.e.returned && out.load()) {
                b.e.returned=c.get(0x201f8,out.releasedStatus) && out.released();
            }
            if (!b.e.returned || !idleOutputs()) r.fail(Error::cleanup);
        }
        if (c.lost || !io.backend.online()) return false;
        safeExit=Base::restore(io);
        return safeExit;
    }
    template<class Backend>
    void run(const calibration::Result *cal,const Sweep *sweep,uint64_t key,Backend &backend,Prior prior={}) {
        auto &r=b.r;
        auto &e=b.e;
        auto &c=b.c;
        if (!r.begin() || !begin()) return;
        if ((slots!=2 && (prior.completed || returnKey(key))) || key>UINT32_MAX || !prior.accepts((uint64_t(prior.completed)<<32)|key)) {
            r.fail(Error::context);
            return;
        }
        out.prior=prior;
        e.previousReceiver=prior.receiver;
        r.rearmed=repeatedLocal=prior.completed!=0;
        previousReference=prior.reference;
        const bool valid=c.online && __atomic_load_n(c.online,__ATOMIC_ACQUIRE) && out.configure(cal,sweep,key);
        c.start=c.timer.nowUS();
        link::Test test(c.pci,c.bar,c.timer,backend,bus,this);
        test.run(valid);
        out.timing=*this;
        if (!safeExit || !entered || !cleaned || e.stage!=9) r.fail(Error::cleanup);
        if (bus.flags&link::restored) r.flags|=record::restored;
        else r.fail(Error::restore);
        r.finished=true;
        r.stage=record::Stage::final;
        out.latchProof=b.serial.latchProof();
        e.serialWrites=b.serial.writes; e.commands=b.serial.commands; e.waitUS=b.serial.spent;
        const auto elapsed=c.timer.nowUS()-c.start;
        r.elapsed=elapsed>UINT32_MAX ? UINT32_MAX : uint32_t(elapsed);
        if (r.error!=Error::none || !c.available() || !b.serial.command(0)) return;
        e.stage=10;
        if (!out.ok()) r.fail(Error::count);
    }
};
template<unsigned slots,class Reader=fast::SlotReader<slots>>
class SlotSession {
    Reader reader{};
    SlotReport<slots> result{};
    bool attempted=false,started=false;
public:
    const SlotReport<slots> &outcome() const { return result; }
    const FullEdge &report() const { return result.edge; }
    bool ready() const { return started && reader.active && reader.fault==fast::Fault::none; }
    bool complete() const { return started && reader.complete(); }
    fast::Fault fault() const { return reader.fault; }
    unsigned framesRead() const { return reader.accepted; }
    unsigned transfers() const { return reader.transfers; }
    template<class PCI,class Timer,class Backend,class Release>
    bool acquire(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,
                 const calibration::Result *cal,const Sweep *sweep,uint64_t key,
                 Backend &backend,Release release,Prior prior={}) {
        if (attempted) return false;
        attempted=true;
        Transfer<PCI,Timer,slots> run(pci,bar,timer,online,result);
        run.run(cal,sweep,key,backend,prior);
        release(&backend,result.timing.bus);
        if (!result.ok() || !run.b.c.available() ||
            !run.b.serial.command(0)) return false;
        if constexpr (slots==2) {
            started=reader.beginReceiver(result.timing.events,result.timing.changed,prior.reference);
        } else {
            fast::Segmented<slots,false> index;
            started=index.parse(result.timing.events,result.timing.changed) && reader.beginSegments(index);
        }
        return started;
    }
    template<class Frame,class Get>
    bool next(unsigned n,Frame &out,Get get) {
        // A manual acquisition accepts arbitrary ADC content. Its proof
        // is the trigger record, address plan, repeated samples and anchors.
        return ready() && reader.next(n,out,get);
    }
};
using Session=SlotSession<2>;
using Batch=fast::PacketStream<Session,marker>;
} // namespace topaz::analog::manual
