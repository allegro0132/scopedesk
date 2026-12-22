#pragma once
#include "../Trigger/PairedStart.hpp"
#include "TomicComparatorStart.hpp"

// Two independent controllers, one transmitter. This trial does not own
// a DMA engine. Tickets contain only host times. No PCI data, thresholds,
// directions or BAR offsets come from the shared page.
namespace topaz::analog::jointgate {
namespace cmp=comparator;
using record::Error;
using dma::pair;
constexpr unsigned exported=0x450148,released=0x450048;
constexpr unsigned limit=PXIeGateDeadlineUS,setupLimit=PXIeGateSetupUS;
constexpr unsigned steps=PXIeGateSteps,listenSteps=PXIeGateListenSteps;
static_assert(steps==5 && listenSteps==4 && (steps+1)*sizeof(PXIeBarrier)<=PXIeBarrierBytes &&
              PXIeGateBegin>PXIeManualQuery && limit==cmp::limit && cmp::count==9);

inline bool observed(unsigned before,unsigned value,bool source,bool active) {
    if (!source) return launch::observed(before,value,false,active);
    return cmp::coldStatus(before) && (value==before || value==0x3c076 || value==0x3c077 ||
        (active ? (value==exported || value==0x46 || (before==2 && value==3)) : value==0x4000));
}

struct Report {
    cmp::Report local{};
    launch::Gate gates[steps]{};
    uint64_t begin=0,arm=0,armed=0,enabled=0,disabled=0,end=0;
    unsigned confirmed=0,echo=0;
    bool source=false,published=false;
    unsigned count() const {return source?steps:listenSteps;}
    bool moved() const {return local.moved();}
    bool timing() const {
        const auto &e=local.edge;
        if (!begin || begin>=end || end-begin>e.control.elapsed || end>=UINT64_MAX-limit ||
            !arm || armed<arm || armed>end || confirmed!=count()) return false;
        uint64_t previous=begin;
        for (unsigned i=0;i<steps;++i) {
            const auto &g=gates[i];
            if (i>=count()) {
                if (g.offer || g.ack) return false;
                continue;
            }
            if (g.offer<previous || g.ack<g.offer || g.ack>end || g.ack-g.offer>=(i?limit:setupLimit))
                return false;
            previous=g.ack;
        }
        if (arm<gates[source?1:0].ack || previous-arm>=limit) return false;
        if (source) {
            if (enabled<gates[0].ack || enabled>gates[1].offer || disabled<gates[3].ack ||
                disabled>gates[4].offer || (echo && echo!=launch::drive)) return false;
        } else if (enabled || disabled || echo) return false;
        for (unsigned n=0;n<3;++n) {
            const unsigned before=source?(n==2?2:1):n;
            const unsigned after=source?(n==2?3:2):n+1;
            if (arm+e.point[3*n].us<(n ? gates[before].ack:armed) ||
                arm+e.point[3*n+2].us>gates[after].offer) return false;
        }
        for (unsigned j=0;j<2;++j) {
            auto a=local.begin[j],b=local.end[j];
            if (!source) { if (a || b) return false; continue; }
            if (a>=limit || b>=limit || a<e.point[2+j*3].us || b<a+30000 ||
                b>e.point[3+j*3].us || arm+a<gates[j+1].ack) return false;
        }
        return true;
    }
    bool valid() const {
        const auto &e=local.edge;
        const auto &r=e.control;
        PXIeTomicEdgeChoice choice{};
        if (!pxieTomicEdgeChoice(e.selection,&choice) || e.profile.key()!=1000 ||
            !r.finished || !r.attempted || r.error!=Error::none || r.code ||
            r.flags!=live::required || e.stage!=10 || !e.route || !e.returned ||
            e.source!=source || e.clock!=source || e.taken!=cmp::count || local.pins!=127 ||
            !observed(local.start[0],local.start[1],source,true) ||
            !observed(local.start[0],local.start[2],source,false) ||
            e.clockBefore!=PXIeClockControl || e.clockAfter!=e.clockBefore ||
            e.clockActive!=(source?analogClock:unsigned(PXIeClockControl)) ||
            r.elapsed>=cmp::total || r.before!=1 || r.finalState!=1 || r.initialRaw || r.initialRecords ||
            (r.oldControl&~4u) || (r.oldEvent&~2u) || r.oldControl!=r.finalControl ||
            r.oldEvent!=r.finalEvent || r.memoryStatus!=0xd3 || r.ratio!=1250 || r.rearmed ||
            r.stoppedMask!=0xffff || r.afterMask!=0xffff || r.records || r.afterRecords ||
            r.emitted || r.biasTrace || r.sources!=4 || r.routeTrace!=15 || r.polls!=9 || r.first!=2 ||
            r.seen!=(moved()?36u:4u) || r.raw!=r.afterRaw ||
            (moved()? (!cmp::cursor(r.raw) || r.raw<e.point[8].raw):r.raw!=0) ||
            r.idlePolls<3 || r.idlePolls>384 || r.configPolls<4 || r.configPolls>512 ||
            r.readyPolls<4+2*e.commands || r.readyPolls>128*(4+2*e.commands) ||
            r.reads>8192 || r.writes>1024 || r.reads!=(source?231u:168u)+r.idlePolls+r.configPolls+r.readyPolls ||
            r.writes!=(source?85u:78u)+e.serialWrites+2*r.idlePolls || !timing()) return false;
        if (source) {
            if (e.channel!=choice.input || e.rising!=choice.rising || e.profile.acMask ||
                e.profile.loadMask || e.commands>64 || e.serialWrites>129 || e.waitUS>=cmp::total ||
                !e.profile.accounting(true,e.rising,e.serialWrites+35,e.commands+15,e.waitUS+150000) ||
                e.waitUS<60000 || r.elapsed<e.point[8].us+e.waitUS-60000+1000) return false;
        } else if (e.commands || e.serialWrites || e.waitUS) return false;
        for (unsigned i=0;i<cmp::count;++i) {
            const auto &p=e.point[i];
            bool active=i>=6 && moved();
            if (local.samples[i] || !cmp::statusOK(p.status) || p.done || p.us>=limit || p.state!=(active?5u:2u) ||
                (active ? (!cmp::cursor(p.raw) || p.raw<=e.point[i-1].raw) : p.raw!=0) ||
                (i && p.us<e.point[i-1].us+cmp::gap)) return false;
        }
        return true;
    }
    bool page(uint64_t op,uint64_t id,uint64_t *out) const {
        if (!id || !out || !valid() || op<PXIeGateBegin || op>PXIeGateTimes) return false;
        const auto &e=local.edge;
        const auto &r=e.control;
        const auto &p=e.profile;
        uint64_t v[64]{};
        v[0]=pair(PXIeStampAPI,source?PXIeGateSource:PXIeGateListener);
        v[1]=id;v[2]=pair(e.selection,p.key());
        if (source) {
            v[3]=pair(p.low[e.channel],p.high[e.channel]);
            for (unsigned i=0;i<2;++i) {
                v[4+i]=pair(p.bias[i][center],p.cap[i]);
                v[6+i]=pair(p.bias[i][down],p.bias[i][up]);
            }
        }
        v[8]=pair(local.start[0],e.clockBefore);v[9]=pair(local.start[1],e.clockActive);
        v[10]=pair(local.start[2],e.clockAfter);
        v[11]=pair(source?exported:launch::listen,source?released:0x10008u);
        v[12]=source ? pair(launch::drive,0x20):0;
        v[13]=pair(echo,local.pins);v[14]=pair(r.polls,r.seen);v[15]=pair(r.sources,r.routeTrace);
        for (unsigned i=0;i<cmp::count;++i) {
            const auto &t=e.point[i];
            v[16+i]=pair(t.us,uint32_t(t.raw));v[25+i]=pair(t.state,t.status);
        }
        for (unsigned j=0;j<2;++j) v[34+j]=pair(local.begin[j],local.end[j]);
        v[36]=pair(e.serialWrites,e.commands);v[37]=pair(e.waitUS,r.elapsed);
        v[38]=pair(packed(r.idlePolls,r.configPolls),r.readyPolls);v[39]=pair(r.reads,r.writes);
        v[40]=pair(r.stoppedMask,r.afterMask);v[41]=pair(r.oldEvent,r.finalEvent);
        v[42]=pair(r.oldControl,r.finalControl);v[43]=pair(r.before,r.finalState);
        v[44]=pair(r.flags,r.memoryStatus);v[45]=pair(r.ratio,e.stage);
        v[46]=r.raw;v[47]=r.afterRaw;
        for (unsigned i=0;i<steps;++i) {v[48+2*i]=gates[i].offer;v[49+2*i]=gates[i].ack;}
        v[58]=begin;v[59]=arm;v[60]=armed;v[61]=enabled;v[62]=disabled;v[63]=end;
        const unsigned offset=op==PXIeGateBegin?0:unsigned(op-PXIeGateQuery)*16;
        for (unsigned i=0;i<16;++i) out[i]=v[offset+i];
        return true;
    }
};

inline bool permits(const Report *p,uint64_t op) {
    if (!p || op==PXIeTopazQuery) return true;
    if (!p->published || !p->valid()) return false;
    return (op>=PXIeGateQuery && op<=PXIeGateTimes) || op==PXIeTopazRecheck ||
        op==PXIeTrimQuery || op==PXIeAnalogQuery || op==PXIeAnalogPage ||
        op==PXIeCalibrationQuery || (op>=PXIeCalibrationFirst && op<PXIeCalibrationFirst+PXIeCalibrationPages);
}

template<class PCI,class Timer,bool Source>
struct Trial {
    using Local=cmp::Trial<PCI,Timer>;
    using Capture=typename Local::Capture;
    static_assert(Capture::rate==1250 && !Capture::usePattern && !Capture::offsetStep);
    Report &report;
    Local local;
    Edge &e;
    record::Result &r;
    Capture &c;
    PXIeBarrier *page;
    bool driving=false,releasedOnce=false;

    Trial(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,Report &data,PXIeBarrier *tickets):
        report(data),local(pci,bar,timer,data.local,online),e(local.e),r(e.control),c(local.c),page(tickets) {}

    bool allowed() {
        if (!page || !c.available() || !local.d.serial.command(2)) return false;
        const auto now=c.timer.nowUS();
        if (now<report.begin || now-report.begin>=cmp::total ||
            (report.arm && now-report.arm>=limit)) return r.fail(Error::timeout);
        for (unsigned i=0;i<=steps;++i) {
            const auto requested=PXIeWaiting(page+i),done=PXIeReleased(page+i);
            if (requested!=(i<steps ? report.gates[i].offer:0) ||
                ((i<report.confirmed || done) && requested!=done)) return r.fail(Error::context);
        }
        return true;
    }
    bool barrier(unsigned i) {
        if (i!=report.confirmed || i>=report.count() || !allowed()) return r.fail(Error::context);
        auto &g=report.gates[i];
        const unsigned bound=i?limit:setupLimit;
        if (g.offer || PXIeReleased(page+i)) return r.fail(Error::context);
        g.offer=c.timer.nowUS();
        if (!g.offer || g.offer==UINT64_MAX) return r.fail(Error::timeout);
        __atomic_store_n(&page[i].waiting,g.offer,__ATOMIC_RELEASE);
        for (unsigned n=0;n<=bound/100;++n) {
            if (!allowed()) return false;
            auto now=c.timer.nowUS();
            const auto answer=PXIeReleased(page+i);
            if (now-g.offer>=bound) return r.fail(Error::timeout);
            if (answer==g.offer) {
                g.ack=c.timer.nowUS();
                ++report.confirmed;
                return g.ack-g.offer<bound && allowed();
            }
            if (answer) return r.fail(Error::context);
            c.timer.delayUS(100);
        }
        return r.fail(Error::timeout);
    }
    bool pins(unsigned i) {
        uint32_t value=dma::missing;
        auto &s=local.d.serial;
        if (report.local.pins!=(1u<<i)-1 || !s.command(2) || !s.is(launch::pfi0,0) ||
            !s.is(launch::pfi1,0) || !c.get(launch::line,value) ||
            (driving ? value && value!=launch::drive:value!=0)) return r.fail(Error::unsafe);
        if (i==2) report.echo=value;
        if (driving && report.echo!=value) return r.fail(Error::mode);
        report.local.pins|=1u<<i;
        return true;
    }
    bool drop() {
        if constexpr (!Source) return true;
        if (!driving || releasedOnce) return !driving;
        releasedOnce=true;
        if (c.lost || !c.available() || !local.d.serial.command(2) ||
            !c.put(launch::line,0x20) || !c.put(launch::line,0)) return r.fail(Error::restore);
        driving=false;
        report.disabled=c.timer.nowUS();
        return local.d.serial.is(launch::line,0);
    }
    bool configure() {
        auto &s=local.d.serial;
        e.stage=1;
        if (!allowed() || !c.preflight() || !pins(0) ||
            !c.get(cmp::input,report.local.start[0]) || !cmp::coldStatus(report.local.start[0]) ||
            !c.get(0x20e00,e.clockBefore) || e.clockBefore!=PXIeClockControl)
            return r.fail(Error::unsafe);
        uint32_t state=0;
        e.stage=2;
        if (!c.setup() || !c.stop(state,true)) return false;
        if constexpr (Source) {
            if (!s.identity() || !s.selectNormal() || !s.enable(e.profile) || !local.d.select() ||
                !local.d.bias(0,!e.rising) || !local.d.bias(1,!e.rising)) return false;
        }
        e.stage=3;e.route=true;
        if (!c.put(cmp::input,0x10000) || !c.put(cmp::input,Source?cmp::selected:launch::listen)) return false;
        if constexpr (Source) {
            e.clock=true;
            if (!c.put(0x20e00,analogClock) || !s.identity(analogClock) || !c.put(cmp::input,exported)) return false;
        }
        if (!c.get(0x20e00,e.clockActive) || e.clockActive!=(Source?analogClock:unsigned(PXIeClockControl)) ||
            !c.get(cmp::input,report.local.start[1]) ||
            !observed(report.local.start[0],report.local.start[1],Source,true) || !pins(1))
            return r.fail(Error::mode);
        return barrier(0);
    }
    bool group(unsigned n) {
        if (!allowed()) return false;
        e.stage=5+n;
        if constexpr (Source) {
            if (n) {
                const unsigned ch=n==1 ? 1-e.channel:e.channel;
                auto &lo=report.local.begin[n-1],&hi=report.local.end[n-1];
                lo=uint32_t(c.timer.nowUS()-report.arm);
                if (!local.d.bias(ch,e.rising)) return false;
                hi=uint32_t(c.timer.nowUS()-report.arm);
                if (hi<lo+30000) return r.fail(Error::timeout);
            }
        } else if (n) c.timer.delayUS(cmp::gap);
        for (unsigned i=0;i<3;++i) if (!allowed() || !local.template observe<false>(n)) return false;
        return true;
    }
    bool trial() {
        if (!configure()) return false;
        e.stage=4;
        if constexpr (Source) {
            // B cannot arm until A has completed the route and the output
            // is stable. A cannot arm until B has three quiet observations.
            if (!allowed()) return false;
            driving=true;
            if (!c.put(launch::line,launch::drive)) return false;
            report.enabled=c.timer.nowUS();
        }
        if (!pins(2) || (Source && !barrier(1)) || !allowed()) return false;
        local.d.epoch=report.arm=c.timer.nowUS();
        if (!c.arm()) return false;
        report.armed=c.timer.nowUS();
        if (!group(0) || (!Source && !barrier(1))) return false;
        // The host waits for B to confirm continued silence after A
        // changes the other input. Only then can the selected path move.
        if (!group(1) || !pins(3) || !barrier(2) || !group(2) || !pins(4) || !barrier(3)) return false;
        if (!drop() || !pins(5) || (Source && !barrier(4))) return false;
        e.stage=8;
        return allowed();
    }
    bool finish(bool ok) {
        auto &s=local.d.serial;
        if (driving && !c.lost) {
            c.cleaning=true;
            c.cleanupStart=c.timer.nowUS();
            if (!drop()) r.fail(Error::restore);
        }
        c.cleanup();
        if (!(r.flags&record::idle) || c.lost || !s.command(2)) return false;
        if (e.clock && !c.put(0x20e00,PXIeClockControl)) return false;
        if (e.route && (!c.put(cmp::input,Source?released:0x10008) || !c.put(cmp::input,0x4000))) return false;
        if (!c.get(0x20e00,e.clockAfter) || !c.get(cmp::input,report.local.start[2])) return false;
        if constexpr (Source) {
            if (s.uncertain || (s.selecting && !s.restoreSource()) || (e.source && !local.d.levels(false)) ||
                !s.release() || (e.source && !s.condition(2,cold,0)) || !s.identity() || !c.health()) return false;
            e.returned=s.returned && !s.touched;
            e.commands=s.commands;e.serialWrites=s.writes;e.waitUS=s.spent;
        } else e.returned=true;
        if (!ok || driving || !pins(6) || e.clockAfter!=PXIeClockControl ||
            !observed(report.local.start[0],report.local.start[2],Source,false) ||
            !c.counts(r.raw,r.records) || !c.counts(r.afterRaw,r.afterRecords)) return false;
        e.stage=9;
        return true;
    }
    void run(const calibration::Result *cal,const Sweep *prior,uint64_t key) {
        if (!r.begin()) return;
        c.start=report.begin=c.timer.nowUS();
        report.source=Source;
        bool qualified=cal && prior && prior->ok() && prior->profile.key()==1000 && cal->ok();
        if constexpr (Source) qualified=qualified && report.local.configure(cal,prior,key);
        else if (qualified) {
            PXIeTomicEdgeChoice x{};
            qualified=pxieTomicEdgeChoice(key,&x);
            e.selection=uint32_t(key);
            e.profile=prior->profile;
        }
        if (!qualified || !page || !report.begin || !c.online || !c.available() || !local.d.serial.command(0)) {
            r.fail(Error::context);
        } else {
            c.pci->ConfigurationWrite16(4,2);
            if (local.d.serial.command(2)) {
                const bool ok=trial();
                if (!ok) r.fail(Error::context);
                if (!c.lost && (c.touched || c.serialTouched) && !finish(ok)) r.fail(Error::restore);
            } else r.fail(Error::decode);
            c.pci->ConfigurationWrite16(4,0);
            if (local.d.serial.command(0)) r.flags|=record::restored;
            else r.fail(Error::restore);
        }
        report.end=c.timer.nowUS();
        auto elapsed=report.end-report.begin;
        r.elapsed=elapsed>UINT32_MAX?UINT32_MAX:uint32_t(elapsed);
        r.finished=true;r.stage=record::Stage::final;
        if (e.stage==9 && r.error==Error::none) e.stage=10;
        if (!report.valid()) r.fail(Error::count);
    }
};

} // namespace topaz::analog::jointgate
