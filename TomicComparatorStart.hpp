#pragma once
#include "TomicEdge.hpp"

// One internal step on each input, other input first. Route the analog
// comparator to Start, leaving Reference waiting. No software pulse,
// DMA backend, line driver, external termination or arbitrary commands.
namespace topaz::analog::comparator {
using record::Error;
using dma::pair;
constexpr unsigned count=PXIeComparatorSamples, gap=PXIeComparatorSpacingUS;
constexpr unsigned limit=PXIeComparatorLimitUS, total=PXIeComparatorTotalUS;
constexpr unsigned input=0x20a50, selected=0x10148, released=0x10048;
// NI k2286 input[2] = [0,0,1,2,0]. Test only the standalone,
// non-exporting comparator. Streams retain their existing slope.
constexpr unsigned localBase=0x20000,localCommand=localBase|0x148,localRelease=localBase|0x48;
static_assert(count==9 && PXIeComparatorBegin>PXIeLaunchStop && PXIeComparatorStop<PXIeManualBegin &&
              input!=trigger::rx && PXIeStreamDivisor==1250 && analogClock==0x11df);

inline bool coldStatus(unsigned v) {return !v || v==2 || v==0x4000;}
inline bool observed(unsigned initial,unsigned v,bool active) {
    // Readback is live status on some revisions. Never echo this value.
    return coldStatus(initial) && (v==initial || v==0x3c076 || v==0x3c077 ||
        (active ? (v==selected || v==0x46 || (initial==2 && v==3)) : v==0x4000));
}
// v223 read 2 -> 0x47 -> 0x3c076 from Start on the disconnected card.
// Keep the stream echo case separate from the no-DMA experiment.
// REF, PXI exports and listeners have other checks.
inline bool localSelected(unsigned before,unsigned value) {
    return observed(before,value,true) || (before==2 && value==0x47);
}
inline bool standaloneSelected(unsigned before,unsigned value) {
    if (!coldStatus(before)) return false;
    if (value==localCommand) return true;
    return value!=selected && localSelected(before,value);
}
// Preserve the observed low bit without assigning it a signal meaning.
// Never use these samples to construct commands or decide cursor motion.
inline bool sampling(unsigned selectedStatus,unsigned sample) {
    if (sample==selectedStatus) return true;
    const auto pair=selectedStatus&~1u;
    return (pair==0x46 || pair==0x3c076 || pair==2) && (sample&~1u)==pair;
}
inline bool localReleased(unsigned before,unsigned active,unsigned value) {
    return active==0x47 ? (before==2 && (value==0x3c076 || value==0x3c077))
                        : observed(before,value,false);
}
inline bool statusOK(unsigned v) {return record::inputMatches(v,0);}
inline bool cursor(uint64_t v) {return v>=64 && v<PXIeRingStride && v%8==0;}

struct Report {
    Edge edge{};
    uint32_t start[3]{dma::missing,dma::missing,dma::missing};
    uint32_t samples[count]{};
    uint32_t begin[2]{},end[2]{},pins=0;
    bool published=false;
    bool moved() const {return edge.taken==count && edge.point[6].state==5;}
    bool configure(const calibration::Result *cal,const Sweep *prior,uint64_t key) {
        PXIeTomicEdgeChoice x{};
        PXIeTomicPlan p{};
        auto &e=edge;
        if (!cal || !prior || !prior->ok() || prior->profile.key()!=1000 ||
            !pxieTomicEdgeChoice(key,&x) || x.input>=2 || !e.profile.resolve(*cal,x.rising,1000) ||
            !e.profile.sameInputs(prior->profile) ||
            !pxieTomicEdgePlanForRange(cal->image,sizeof cal->image,key,20,1000,&p) ||
            p.offsetDAC!=e.profile.bias[x.input][center]) return false;
        e.profile.low[x.input]=p.lowDAC;
        e.profile.high[x.input]=p.highDAC;
        e.selection=uint32_t(key);
        e.channel=x.input;
        e.rising=x.rising;
        return true;
    }
    bool valid() const {
        const auto &e=edge;
        const auto &r=e.control;
        PXIeTomicEdgeChoice x{};
        if (!pxieTomicEdgeChoice(e.selection,&x) || x.input!=e.channel || x.rising!=e.rising ||
            e.profile.key()!=1000 || e.profile.acMask || e.profile.loadMask ||
            !r.finished || !r.attempted || r.error!=Error::none || r.code || r.flags!=live::required ||
            !e.source || !e.route || !e.clock || e.stage!=10 || !e.returned || e.taken!=count || pins!=127 ||
            !standaloneSelected(start[0],start[1]) || !localReleased(start[0],start[1],start[2]) ||
            e.clockBefore!=PXIeClockControl || e.clockActive!=analogClock || e.clockAfter!=e.clockBefore ||
            r.elapsed>=total || r.elapsed<e.waitUS+6*gap+1000 || r.before!=1 || r.finalState!=1 ||
            (r.oldControl&~4u) || (r.oldEvent&~2u) || r.oldControl!=r.finalControl || r.oldEvent!=r.finalEvent || r.memoryStatus!=0xd3 ||
            r.ratio!=1250 || r.stoppedMask!=0xffff || r.afterMask!=0xffff || r.rearmed ||
            r.initialRaw || r.initialRecords || r.records || r.afterRecords || r.emitted || r.biasTrace ||
            r.sources!=4 || r.routeTrace!=15 || r.polls!=count || r.first!=2 ||
            r.seen!=(moved()?36u:4u) || r.idlePolls<3 || r.idlePolls>384 ||
            r.configPolls<4 || r.configPolls>512 || r.readyPolls<4+2*e.commands ||
            r.readyPolls>128*(4+2*e.commands) || r.reads>8192 || r.writes>1024 ||
            r.writes!=81+e.serialWrites+2*r.idlePolls ||
            r.reads!=230+count+r.idlePolls+r.configPolls+r.readyPolls ||
            r.raw!=r.afterRaw || (moved()? (!cursor(r.raw) || r.raw<e.point[8].raw):r.raw!=0))
            return false;
        // Four bias changes instead of nine in the two-reference test.
        if (e.commands>64 || e.serialWrites>129 || e.waitUS>=total ||
            !e.profile.accounting(true,e.rising,e.serialWrites+35,e.commands+15,e.waitUS+150000))
            return false;
        for (unsigned i=0;i<count;++i) {
            const auto &p=e.point[i];
            const bool active=i>=6 && moved();
            if (!sampling(start[1],samples[i]) || !statusOK(p.status) || p.done || p.us>=limit || p.state!=(active?5u:2u) ||
                (active ? (!cursor(p.raw) || p.raw<=e.point[i-1].raw) : p.raw!=0) ||
                (i && p.us<e.point[i-1].us+gap)) return false;
        }
        for (unsigned j=0;j<2;++j) {
            if (begin[j]>=limit || end[j]>=limit || begin[j]<e.point[2+j*3].us ||
                end[j]<begin[j]+30000 || end[j]>e.point[3+j*3].us) return false;
        }
        return r.elapsed>=e.point[8].us+e.waitUS-60000+1000;
    }
    bool page(uint64_t op,uint64_t id,uint64_t *out) const {
        if (!out || !id || op<PXIeComparatorBegin || op>PXIeComparatorStop || !valid()) return false;
        const auto &e=edge;
        const auto &r=e.control;
        const auto &p=e.profile;
        uint64_t v[48]{};
        v[0]=pair(PXIeStampAPI,moved()?PXIeComparatorMoved:PXIeComparatorQuiet);
        v[1]=id;v[2]=pair(e.selection,p.key());v[3]=pair(p.low[e.channel],p.high[e.channel]);
        for (unsigned i=0;i<2;++i) {
            v[4+i]=pair(p.bias[i][center],p.cap[i]);
            v[6+i]=pair(p.bias[i][down],p.bias[i][up]);
        }
        v[8]=pair(start[0],e.clockBefore);v[9]=pair(start[1],e.clockActive);v[10]=pair(start[2],e.clockAfter);
        v[11]=pair(localBase,localCommand);v[12]=pair(localRelease,0x4000);
        v[13]=pair(r.sources,r.routeTrace);v[14]=pair(r.polls,r.seen);
        v[15]=pair(pins,e.taken);
        for (unsigned i=0;i<count;++i) {
            const auto &t=e.point[i];
            v[16+i]=pair(t.us,uint32_t(t.raw));
            // Byte 3 identifies the observation. Bits 4...23 contain the
            // selector read, leaving the original state in bits 0...3.
            v[25+i]=pair(((0xa0u+i)<<24)|(samples[i]<<4)|t.state,t.status);
        }
        for (unsigned j=0;j<2;++j) v[34+j]=pair(begin[j],end[j]);
        v[36]=pair(e.serialWrites,e.commands);v[37]=pair(e.waitUS,r.elapsed);
        v[38]=pair(packed(r.idlePolls,r.configPolls),r.readyPolls);v[39]=pair(r.reads,r.writes);
        v[40]=pair(r.stoppedMask,r.afterMask);v[41]=pair(r.oldEvent,r.finalEvent);
        v[42]=pair(r.oldControl,r.finalControl);v[43]=pair(r.before,r.finalState);
        v[44]=pair(r.flags,r.memoryStatus);v[45]=pair(r.ratio,e.stage);
        v[46]=r.raw;v[47]=r.afterRaw;
        const unsigned offset=op==PXIeComparatorStop?32u:op==PXIeComparatorTimes?16u:0u;
        for (unsigned i=0;i<16;++i) out[i]=v[offset+i];
        return true;
    }
};

inline bool permits(const Report *p,uint64_t op) {
    if (!p || op==PXIeTopazQuery) return true;
    if (!p->published || !p->valid()) return false;
    return (op>=PXIeComparatorQuery && op<=PXIeComparatorStop) || op==PXIeTopazRecheck ||
        op==PXIeTrimQuery || op==PXIeAnalogQuery || op==PXIeAnalogPage ||
        op==PXIeCalibrationQuery || (op>=PXIeCalibrationFirst && op<PXIeCalibrationFirst+PXIeCalibrationPages);
}

template<class PCI,class Timer>
struct Trial {
    using Driver=Detect<PCI,Timer,record::Layout::ring>;
    using Capture=typename Driver::Capture;
    static_assert(Capture::rate==1250 && !Capture::usePattern && !Capture::offsetStep);
    Report &report;
    Edge &e;
    record::Result &r;
    Driver d;
    Capture &c;
    Trial(PCI *pci,uint8_t bar,Timer &timer,Report &result,uint32_t *online):
        report(result),e(report.edge),r(e.control),d(pci,bar,timer,e,online),c(d.c) {}
    bool pins(unsigned i) {
        auto &s=d.serial;
        if (report.pins!=(1u<<i)-1 || !s.command(2) || !s.is(trigger::tx,0) ||
            !s.is(0x20a30,0) || !s.is(0x20a34,0)) return r.fail(Error::unsafe);
        report.pins|=1u<<i;
        return true;
    }
    // The standalone experiment samples START alongside the nine points.
    // The backplane receiver and emitter have their own selector audit.
    template<bool readSelector> bool observe(unsigned n) {
        const unsigned i=e.taken;
        if (i>=count || n!=i/3 || !d.serial.command(2)) return r.fail(Error::context);
        if (i%3) {
            const auto before=c.timer.nowUS();
            c.timer.delayUS(gap);
            if (c.timer.nowUS()-before<gap) return r.fail(Error::timeout);
        }
        auto &p=e.point[i];
        if (!c.put(0x20184,0x28) || !c.get(0x201a0,p.state) ||
            (p.state!=10 && !c.put(0x20184,8))) return false;
        if (!i) r.first=p.state;
        ++r.polls;
        r.state=p.state;
        if (p.state>16) return r.fail(Error::state);
        r.seen|=1u<<p.state;
        if (!c.counts(p.raw,p.done) || !c.get(0x201f8,p.status)) return false;
        if constexpr (readSelector) {
            if (!c.get(input,report.samples[i])) return false;
            if (!sampling(report.start[1],report.samples[i])) return r.fail(Error::mode);
        }
        const auto elapsed=c.timer.nowUS()-d.epoch;
        if (elapsed>=limit || (i && elapsed<e.point[i-1].us+gap)) return r.fail(Error::timeout);
        p.us=uint32_t(elapsed);
        ++e.taken;
        if (p.done || !statusOK(p.status)) return r.fail(Error::status);
        const bool active=i>=6 && e.point[6].state==5;
        return (active ? (p.state==5 && cursor(p.raw) && p.raw>e.point[i-1].raw)
                       : (p.state==2 && !p.raw)) || r.fail(Error::state);
    }
    bool trial() {
        e.stage=1;
        auto &s=d.serial;
        if (!c.preflight() || !pins(0) || !s.identity() ||
            !c.get(input,report.start[0]) || !coldStatus(report.start[0]) ||
            !c.get(0x20e00,e.clockBefore) || e.clockBefore!=PXIeClockControl)
            return r.fail(Error::unsafe);
        e.stage=2;
        uint32_t state=0;
        if (!c.setup() || !c.stop(state,true) || !s.selectNormal() || !s.enable(e.profile) ||
            !d.select() || !d.bias(0,!e.rising) || !d.bias(1,!e.rising)) return false;
        e.stage=3;
        e.route=true;
        if (!c.put(input,localBase) || !c.put(input,localCommand)) return false;
        e.clock=true;
        if (!c.put(0x20e00,analogClock) || !c.get(0x20e00,e.clockActive) ||
            e.clockActive!=analogClock || !c.get(input,report.start[1]) ||
            !standaloneSelected(report.start[0],report.start[1]) || !s.identity(analogClock) ||
            !pins(1)) return r.fail(Error::mode);
        e.stage=4;
        d.epoch=c.timer.nowUS();
        if (!c.arm()) return false;
        for (unsigned n=0;n<3;++n) {
            e.stage=5+n;
            if (n) {
                const unsigned ch=n==1?1-e.channel:e.channel;
                report.begin[n-1]=uint32_t(c.timer.nowUS()-d.epoch);
                if (!d.bias(ch,e.rising)) return false;
                report.end[n-1]=uint32_t(c.timer.nowUS()-d.epoch);
                if (report.end[n-1]<report.begin[n-1]+30000) return r.fail(Error::timeout);
            }
            for (unsigned j=0;j<3;++j) if (!observe<true>(n)) return false;
            if (!pins(n+2)) return false;
        }
        e.stage=8;
        return true;
    }
    bool finish(bool ok) {
        c.cleanup();
        auto &s=d.serial;
        if (!(r.flags&record::idle) || c.lost || !s.command(2)) return false;
        // Always take the gate down before touching the input relays.
        if (e.clock && !c.put(0x20e00,PXIeClockControl)) return false;
        if (e.route && (!c.put(input,localRelease) || !c.put(input,0x4000))) return false;
        if (!c.get(0x20e00,e.clockAfter) || !c.get(input,report.start[2])) return false;
        const bool neutral=e.clockAfter==PXIeClockControl && localReleased(report.start[0],report.start[1],report.start[2]);
        const bool isolated=ok && pins(5);
        if (s.uncertain || (s.selecting && !s.restoreSource()) || (e.source && !d.levels(false)) ||
            !s.release() || (e.source && !s.condition(2,cold,0)) || !s.identity() || !c.health()) return false;
        e.returned=s.returned && !s.touched;
        e.commands=s.commands;e.serialWrites=s.writes;e.waitUS=s.spent;
        if (!neutral || !isolated || !pins(6) || !c.counts(r.raw,r.records) ||
            !c.counts(r.afterRaw,r.afterRecords)) return false;
        e.stage=9;
        return true;
    }
    void run(const calibration::Result *cal,const Sweep *prior,uint64_t key) {
        if (!r.begin()) return;
        c.start=c.timer.nowUS();
        if (!report.configure(cal,prior,key) || !c.online || !c.available() || !d.serial.command(0)) {
            r.fail(Error::context);
        } else {
            c.pci->ConfigurationWrite16(4,2);
            if (d.serial.command(2)) {
                const bool ok=trial();
                if (!ok) r.fail(Error::context);
                if (!c.lost && (c.touched || c.serialTouched) && !finish(ok)) r.fail(Error::restore);
            } else r.fail(Error::decode);
            c.pci->ConfigurationWrite16(4,0);
            if (d.serial.command(0)) r.flags|=record::restored;
            else r.fail(Error::restore);
        }
        const auto us=c.timer.nowUS()-c.start;
        r.elapsed=us>UINT32_MAX?UINT32_MAX:uint32_t(us);
        r.finished=true;r.stage=record::Stage::final;
        if (e.stage==9 && r.error==Error::none) e.stage=10;
        if (!report.valid()) r.fail(Error::count);
    }
};

} // namespace topaz::analog::comparator
