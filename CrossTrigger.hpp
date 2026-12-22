#pragma once
#include "TriggerPath.hpp"

// One reference source on the dedicated SD200 link. B never has a write
// path to the transmitter. The burst itself never installs descriptors.
namespace topaz::cross {
using trigger::rx;
using trigger::tx;
using trigger::mux;
using trigger::activeMux;
using trigger::Selection;
using record::Error;
using record::Stage;
using dma::pair;
using dma::missing;

constexpr uint32_t exported=0x458100, enabled=0x2322, disabled=0x2022;
constexpr uint32_t waitUS=220000, pollLimit=320, pulseDelayUS=8000;
constexpr uint32_t required=record::success;
static_assert(PXIeRecordSegments==2 && PXIeStreamBias==0 && PXIeCrossDivisor==1);

struct Visit {
    uint64_t first=0,last=0,left=0,pulseBegin=0,pulseEnd=0;
    uint32_t writesAt=0,raw=missing,done=missing;
    bool complete(bool source,unsigned index) const {
        return first && last>=first && left>=last && done==index && raw>=64 &&
               raw<PXIeCrossStride-PXIeStreamGuard && (source ?
               (pulseBegin>=first+pulseDelayUS && pulseBegin>=last && pulseEnd>=pulseBegin &&
                pulseEnd<=left && writesAt>0) : (!pulseBegin && !pulseEnd && !writesAt));
    }
};
struct Evidence {
    record::Result control;
    Selection before, active, after;
    Visit slots[2];
    uint64_t epoch=0, armed=0,peerWait=0,outputOn=0,outputOff=0,finishedAt=0;
    uint32_t stage=0, entered=0, passed=0, enableRead=missing;
    bool source=false, attempted=false, ready=false;
    bool timed=false,masterRequested=false;
    uint64_t masterStart=0, masterReleased=0;
    uint64_t barrierOpen=0, barrierConfirmed=0;
    uint32_t barrierPolls=0;
    bool announced=false, changed=false, driveRequested=false, releaseIssued=false;

    bool valid() const {
        const auto &r=control;
        return attempted && r.attempted && r.finished && !r.code && r.error==Error::none &&
            r.flags==required && r.before==1 && r.state==10 && r.finalState==1 && !r.initialRaw &&
            !r.initialRecords && r.slotReady() && r.status==0xc03 && r.ratio==PXIeCrossDivisor &&
            r.routeTrace==15 && r.emitted==(source ? 12u : 0u) && r.sources==4 && !r.biasTrace &&
            r.finalControl==r.oldControl && r.finalEvent==r.oldEvent &&
            r.stoppedMask==dma::link::all && r.afterMask==dma::link::all &&
            r.elapsed<350000 && r.polls>=3 && r.polls<=pollLimit &&
            r.reads<=1100 && r.writes<=1700 && stage==9 && changed &&
            before.safe() && !before.route && after.output==0 && after.route==before.route &&
            (source ? (peerWait && outputOn>=peerWait && outputOn-peerWait<100000 &&
                       slots[1].pulseEnd>=peerWait && slots[1].pulseEnd-peerWait<160000 && driveRequested && releaseIssued && epoch<=outputOn && outputOn<=armed &&
                       outputOff>=slots[1].pulseEnd && outputOff<=finishedAt && !announced &&
                       (enableRead==0 || enableRead==enabled)) :
                      (!peerWait && !driveRequested && !releaseIssued && !outputOn && !outputOff && announced &&
                       enableRead==missing && active.matches(before) && after.restored(before))) &&
            entered==2 && passed==2 && epoch<=armed && armed<=slots[0].first &&
            slots[0].complete(source,0) && slots[1].complete(source,1) &&
            slots[0].left<=slots[1].first && slots[1].left<=finishedAt &&
            finishedAt-epoch==r.elapsed;
    }
    void path(uint64_t *v) const {
        v[0]=pair(stage,ready);
        v[1]=pair(before.output,before.input);
        v[2]=pair(before.route,active.output);
        v[3]=pair(active.input,active.route);
        v[4]=pair(after.output,after.input);
        v[5]=pair(after.route,enableRead);
        v[6]=pair(entered,passed);
        v[7]=pair(source|(uint32_t(announced)<<1)|(uint32_t(changed)<<2)|
                  (uint32_t(driveRequested)<<3)|(uint32_t(releaseIssued)<<4),uint32_t(timed)|(uint32_t(masterRequested)<<1));
        v[8]=epoch; v[9]=armed; v[10]=outputOn; v[11]=outputOff; v[12]=finishedAt;
        v[13]=pair(slots[0].writesAt,slots[1].writesAt);
        v[14]=pair(slots[0].raw,slots[0].done);
        v[15]=pair(slots[1].raw,slots[1].done);
    }
    void timestamps(uint64_t *v) const {
        for (unsigned n=0;n<2;++n) {
            const auto &s=slots[n];
            v[n*5]=s.first; v[n*5+1]=s.last; v[n*5+2]=s.left;
            v[n*5+3]=s.pulseBegin; v[n*5+4]=s.pulseEnd;
        }
        v[10]=peerWait;
        v[11]=masterStart; v[12]=masterReleased;
        v[13]=barrierOpen; v[14]=barrierConfirmed; v[15]=barrierPolls;
    }
};

// The source and receiver are different template instantiations. An
// incoming selector cannot choose which one runs on a given PCI device.
template<bool Source,class PCI,class Timer,bool jointListener=false,unsigned slots=2>
struct Burst {
    static_assert(!(jointListener && Source) && (slots==2 || (jointListener && (slots==4 || slots==8 || slots==16))));
    record::Capture<PCI,Timer,true,true,record::Layout::shared,1000,false,slots,jointListener> c;
    Evidence &e;
    record::Result &r;
    Burst(PCI *pci,uint8_t bar,Timer &timer,Evidence &s,uint32_t *online):
        c{pci,bar,timer,s.control,online},e(s),r(s.control) {}
    bool command(uint16_t expected) {
        uint16_t current=0xffff;
        c.pci->ConfigurationRead16(4,&current);
        return current==expected || r.fail(Error::command);
    }
    bool set(uint16_t value) {
        c.pci->ConfigurationWrite16(4,value);
        return command(value);
    }
    bool selectInput(record::Origin origin={}) {
        e.stage=1;
        if ((r.resumedJointSteps && (Source || !jointListener || slots!=4 || !r.rearmed)) ||
            !c.preflight() || !e.before.read(c) || !e.before.listenerReady(r.resumedJointSteps))
            return r.fail(Error::unsafe);
        e.stage=2;
        if (!c.setup(!Source,origin) || !command(2)) return false;
        r.stage=Stage::arm;
        uint32_t stopped=missing;
        if (!c.stop(stopped,true) || !c.put(mux,15)) return false;
        e.changed=true;
        e.stage=3;
        if constexpr (Source) {
            // Finalize the reference path BEFORE enabling the only driver.
            if (!c.put(rx,0x18100) || !c.put(mux,activeMux) || !c.put(rx,exported) ||
                !e.active.read(c) || e.active.output ||
                (e.active.route && e.active.route!=activeMux) || !command(2))
                return r.fail(Error::mode);
            e.stage=4;
            if (!e.peerWait || c.timer.nowUS()-e.peerWait>=100000) return r.fail(Error::timeout);
            if (!c.put(tx,enabled)) return false;
            e.driveRequested=true;
            e.outputOn=c.timer.nowUS();
            if (!c.get(tx,e.enableRead) || (e.enableRead && e.enableRead!=enabled))
                return r.fail(Error::mode);
        } else if (!c.put(rx,trigger::selected) || !c.put(mux,activeMux) || !e.active.read(c) ||
                   !e.active.listenerActive(e.before,r.resumedJointSteps)) return r.fail(Error::mode);
        e.stage=5;
        return true;
    }
    bool startCapture() {
        if (e.stage!=5 || e.armed) return r.fail(Error::context);
        if (!command(2) || !c.arm()) return false;
        e.armed=c.timer.nowUS();
        e.stage=6;
        return true;
    }
    bool pulse(Visit &s) {
        if constexpr (!Source) return r.fail(Error::context);
        if (s.pulseBegin || e.entered!=e.passed+1 || e.passed>=2 || !command(2))
            return r.fail(Error::state);
        s.pulseBegin=c.timer.nowUS();
        if (s.pulseBegin-e.peerWait>=160000 || s.pulseBegin<s.first+pulseDelayUS || !c.put(rx,0x454100)) return r.fail(Error::timeout);
        r.emitted|=4u<<e.passed;
        s.writesAt=r.writes;
        if (!c.put(rx,exported)) return false;
        s.pulseEnd=c.timer.nowUS();
        return true;
    }
    template<bool longReceiver=false,class Notify>
    bool observe(Notify &notify,bool holdCompletion=false) {
        static_assert(slots==2 && (!longReceiver || !Source));
        if (longReceiver && !holdCompletion) return r.fail(Error::context);
        while (r.polls<pollLimit) {
            const auto t=c.timer.nowUS();
            if (t-e.armed>=waitUS || !command(2)) return r.fail(Error::timeout);
            ++r.polls;
            if (!c.put(0x20184,0x28) || !c.get(0x201a0,r.state) ||
                ((!holdCompletion || r.state!=10) && !c.put(0x20184,8))) return false;
            if (r.polls==1) r.first=r.state;
            if (r.state!=3 && r.state!=5 && r.state!=6 && r.state!=10) return r.fail(Error::state);
            r.observe();
            r.seen|=1u<<r.state;
            if (r.state==5) {
                if (e.passed>=2) return r.fail(Error::state);
                auto &s=e.slots[e.passed];
                if (e.entered==e.passed) {
                    ++e.entered;
                    uint64_t raw=0,done=0;
                    if (!c.counts(raw,done) || done!=e.passed || raw<64 ||
                        raw>=PXIeCrossStride-PXIeStreamGuard) return r.fail(Error::count);
                    s.first=t; s.raw=uint32_t(raw); s.done=uint32_t(done);
                    if (!Source && !e.passed) {
                        if (!notify()) return r.fail(Error::context);
                        e.announced=true;
                    }
                }
                if (!s.pulseBegin) s.last=t;
                if constexpr (Source) {
                    if (!s.pulseBegin && t-s.first>=pulseDelayUS && !pulse(s)) return false;
                }
            } else {
                if (e.entered>e.passed) {
                    auto &s=e.slots[e.passed];
                    s.left=c.timer.nowUS();
                    if (!s.complete(Source,e.passed)) return r.fail(Error::state);
                    ++e.passed;
                }
                if (r.state==10) {
                    if (e.passed!=2) return r.fail(Error::state);
                    r.flags|=record::complete;
                    return true;
                }
                if ((r.state==6 && !e.passed) || (r.state==3 && e.passed==2)) return r.fail(Error::state);
            }
            // A visit lasts until the first non-5 observation. Keep pulses
            // distinct even when the next pretrigger interval is short.
            if (r.state==5 && (!Source || !e.slots[e.passed].pulseBegin))
                c.timer.delayUS(!Source && holdCompletion ? (longReceiver ? 750 : 500) : 1000);
            else c.timer.delayUS(100);
        }
        return r.fail(Error::timeout);
    }
    bool observeCounts() {
        e.stage=7;
        c.timer.delayUS(500);
        return c.counts(r.raw,r.records);
    }
    bool closeRecord(unsigned loadMask=0) {
        if (e.stage!=7 || !c.pending || !(r.flags&record::complete)) return r.fail(Error::context);
        r.stage=Stage::stop;
        if (!c.stop(r.finalState,false)) return false;
        r.flags|=record::stopped;
        if (!c.get(0x201f8,r.status) || !c.counts(r.afterRaw,r.afterRecords)) return false;
        if (!r.slotReady<slots>(loadMask) || !record::inputMatches(r.status,loadMask)) return r.fail(Error::count);
        r.flags|=record::counted;
        e.stage=8;
        return true;
    }
    void restoreInput(bool complete,unsigned loadMask=0) {
        const bool finished=complete && r.error==Error::none && closeRecord(loadMask);
        c.cleanup();
        if (e.changed && (!c.put(mux,e.before.route) || !e.after.read(c) ||
            e.after.output || e.after.route!=e.before.route ||
            (!Source && !e.after.listenerRestored(e.before,r.resumedJointSteps)))) r.fail(Error::restore);
        if (finished && (r.flags&record::healthy)) e.stage=9;
    }
    void release() {
        if constexpr (Source) {
            if (e.driveRequested && !e.releaseIssued && !c.lost) {
                c.cleaning=true;
                c.cleanupStart=c.timer.nowUS();
                if (c.put(tx,disabled) && c.put(tx,0)) {
                    e.releaseIssued=true;
                    e.outputOff=c.timer.nowUS();
                    uint32_t output=missing;
                    if (!c.get(tx,output) || output) r.fail(Error::restore);
                } else r.fail(Error::restore);
                c.cleaning=false;
            }
        }
    }
    template<class Notify>
    void run(bool valid,Notify notify,uint64_t peerWait=0) {
        if (e.attempted || !r.begin()) return;
        e.attempted=true;
        e.source=Source;
        e.peerWait=peerWait;
        c.start=e.epoch=c.timer.nowUS();
        if (!valid || (Source ? (!peerWait || e.epoch-peerWait>=100000) : bool(peerWait)) ||
            !c.available() || !command(0)) r.fail(Error::context);
        else {
            const bool decoded=set(2);
            const bool complete=decoded && selectInput() && startCapture() && observe(notify);
            if (decoded && !c.lost && command(2)) {
                release();
                restoreInput(complete && r.error==Error::none && observeCounts());
            }
            if (set(0)) r.flags|=record::restored;
            else r.fail(Error::restore);
        }
        r.finished=true;
        r.stage=Stage::final;
        e.finishedAt=c.timer.nowUS();
        const auto elapsed=e.finishedAt-c.start;
        r.elapsed=elapsed>UINT32_MAX ? UINT32_MAX : uint32_t(elapsed);
        e.ready=e.valid();
        if (!e.ready) r.fail(Error::context);
    }
};
} // namespace topaz::cross

