#pragma once
#include "TriggerPath.hpp"
#include "../../Shared/Headers/TriggerBarrier.h"
#include "../../Shared/Headers/StreamRing.h"

// A single start event on PXI_Trig0. These CPU-only gates do not convey
// register values, addresses or credits. The listener has no drive path.
namespace topaz::launch {
using record::Error;
using dma::pair;
constexpr uint32_t input=0x20a50, line=0x20a10, pfi0=0x20a30, pfi1=0x20a34;
constexpr uint32_t drive=0x120, exported=0x458100, listen=0x10108;
constexpr uint32_t settle=PXIeLaunchSpacingUS, window=PXIeLaunchDeadlineUS;
constexpr unsigned steps=PXIeLaunchSteps, listenSteps=PXIeLaunchListenSteps;
static_assert(steps==5 && listenSteps==3 && steps*sizeof(PXIeBarrier)<=PXIeBarrierBytes &&
              PXIeLaunchBegin>PXIeToneStart && PXIeLaunchStop<PXIeManualBegin);

struct Latch {
    uint32_t us=0,raw=0;
};
struct Gate {
    uint64_t offer=0,ack=0;
};
inline bool statusOK(uint32_t x) {return x && x<=0xffff && !(x&0x100);}
inline bool cold(uint32_t x) {return !x || x==2 || x==0x4000;}
// c.setup() issues 0x4000 at this selector. v225 sampled the port
// only *after* that write. Bind the observed idle status to the cold
// read from this same no-DMA check. Neither value is a command.
inline bool setupStatus(uint32_t before,uint32_t value) {
    return PXIeRingSetupPair(before,value)!=0;
}
inline bool observed(uint32_t before,uint32_t value,bool source,bool active) {
    // The returned status and the DSF command have different meanings.
    // Never use a returned word as an input to a write.
    return cold(before) && (value==before || value==0x3c076 || value==0x3c077 ||
        (active ? (value==(source?exported:listen) || (before==2 && value==3)) : value==0x4000));
}
// Before line drive the v233 source returned 0x2003. A standalone v277
// check confirmed it twice and saw 0x3c076 again after release.
// This is an observation only, never a selector write or a pin permission.
inline bool trialSelection(uint32_t before,uint32_t setup,uint32_t value,bool source) {
    return setupStatus(before,setup) && (observed(before,value,source,true) ||
        (source && before==2 && setup==0x3c076 && value==0x2003));
}
struct Receipt {
    uint64_t begin=0,end=0,arm=0,armed=0,enabled=0,pulse=0,pulsed=0,disabled=0;
    Gate gates[steps]{};
    Latch waiting[3]{},moving[3]{};
    uint32_t before=dma::missing,selected=dma::missing,released=dma::missing,echo=0;
    // Only software-pulse paired rings use the compact two-reading form.
    // Standalone trials retain their dedicated third page.
    // A second Live arm follows a closed journal entry. Both reads must
    // show the released receiver. This is never a cold selector or a write.
    bool liveRearm=false;
    uint32_t streamSetup=dma::missing;
    bool setupMatches(uint32_t x) const {
        return liveRearm ? (!gated() && before==0x3c076 && x==0x3c076):setupStatus(before,x);
    }
    bool pulseSelection(uint32_t setup,uint32_t x) const {
        return liveRearm ? (setupMatches(setup) && x==(source?0x2003u:0x3c077u)):
                           trialSelection(before,setup,x,source);
    }
    uint32_t trialEcho=dma::missing,streamEcho=dma::missing;
    bool checkedTrial(uint32_t setup) const {
        return !gated() && !liveRearm && streamSetup==dma::missing && streamEcho==dma::missing && selected==trialEcho &&
            trialSelection(before,setup,selected,source);
    }
    // Word 24 retains both reads. Bits 31:24 identify the exact cold
    // and setup pair. Bits 23:0 are the independently repeated selector.
    // The first selector is still unmodified in bits 63:32.
    uint32_t setupWord() const {
        if (gated() || trialEcho!=dma::missing || streamEcho!=selected ||
            streamEcho>0xffffffu || !pulseSelection(streamSetup,selected)) return 0;
        const unsigned pairCode=liveRearm ? 7:streamSetup==0 ? 1:streamSetup==2 ? 2:
            streamSetup==0x3c076 ? 6:before==0 ? 3:before==2 ? 4:5;
        return PXIeRingPulseConfirmBase|(pairCode<<24)|streamEcho;
    }
    uint32_t lastWait=0,waitStatus=0,runStatus=0,activePolls=0,first=0,seen=0;
    uint32_t pins=0,confirmed=0,quiet=0,samples=0;
    bool source=false;
    // The analog stream uses the existing 32-word, two-phase header.
    // There is no pulse. Words 15 and 16 bracket the source wait and the
    // last three latches may instead document a clean no-start outcome.
    uint64_t watch=0,decision=0;
    uint32_t marker=0,checks=0,detected=0,low=0,high=0;
    // Copied from the checked front end. Validate both phases and all
    // intermediate quiet reads against this card's requested termination.
    uint32_t loadMask=0;
    bool expired=false;
    uint32_t primedUS=0,otherUS=0;
    bool internalStep() const {return source && PXIeDuoStepRole(marker);}
    bool gated() const {return marker!=0;}
    unsigned count() const {
        return source?steps:gated()?unsigned(PXIeGateListenSteps):listenSteps;
    }
    uint32_t deadline() const {return gated()?unsigned(PXIeGateDeadlineUS):window;}
    bool validMode(uint32_t x,bool active) const {
        if (liveRearm) return setupMatches(streamSetup) && (active ? pulseSelection(streamSetup,x):x==0x3c076);
        if (!gated() || !source) return observed(before,x,source,active);
        return cold(before) && (x==before || x==0x3c076 || x==0x3c077 ||
            (active ? (x==0x450148 || x==0x46 || (before==2 && x==3)):x==0x4000));
    }
    bool gateOK(bool running) const {
        constexpr unsigned span=PXIeGateDeadlineUS;
        const uint64_t bound=running?gates[count()-1].ack:end;
        if (!PXIeDuoGateChoice(marker) || source!=bool(PXIeDuoSource(marker)) || pulse || pulsed ||
            !begin || bound<=begin || bound-begin>=1200000000 || bound>=UINT64_MAX-span ||
            arm<begin || armed<arm || armed>bound || armed-arm>=8000 || confirmed!=count() ||
            !validMode(selected,true) || !record::inputMatches(waitStatus,loadMask) ||
            !record::inputMatches(runStatus,loadMask) ||
            pins!=(running?63u:127u) || quiet!=3 || samples!=3 ||
            (running ? (end || released!=dma::missing):!validMode(released,false))) return false;
        uint64_t prev=begin;
        for (unsigned i=0;i<steps;++i) {
            const auto &g=gates[i];
            if (i==count()) {
                if (g.offer || g.ack) return false;
                continue;
            }
            if (g.offer<prev || g.ack<g.offer || g.ack>bound ||
                g.ack-g.offer>=(i?span:unsigned(PXIeGateSetupUS))) return false;
            prev=g.ack;
        }
        if (arm<gates[source?1:0].ack || prev<armed || prev-arm>=span || lastWait>=span ||
            arm+lastWait<gates[source?2:1].ack || arm+lastWait>gates[source?3:2].offer) return false;
        if (internalStep()) {
            if (loadMask || checks<2 || checks>PXIeRingGatePolls ||
                primedUS<60000 || primedUS>=100000 || begin+primedUS>gates[0].offer ||
                otherUS>=span || watch>bound ||
                arm+otherUS<watch+30000+PXIeRingGateSpacingUS ||
                decision<arm+otherUS+30000+(checks-1)*PXIeRingGateSpacingUS) return false;
        } else if (primedUS || otherUS || (PXIeDuoStepRole(marker) && loadMask)) return false;
        if (source) {
            if (low<1024 || low>3072 || high<1024 || high>3072 || low==high || (echo && echo!=drive) ||
                enabled<gates[0].ack || enabled>gates[1].offer ||
                disabled<gates[3].ack || disabled>gates[4].offer ||
                !checks || checks>PXIeRingGatePolls || watch<arm+lastWait || watch>bound ||
                decision<watch+checks*PXIeRingGateSpacingUS || decision>arm+moving[0].us ||
                (expired ? (checks!=PXIeRingGatePolls || detected!=2):
                 (detected!=3 && detected!=5) || (detected==5 && first!=5))) return false;
        } else if (low || high || enabled || disabled || echo || watch || decision || checks || detected)
            return false;
        if (expired ? (first!=2 || seen!=4 || activePolls!=3):
            !((first==3 && seen==40 && activePolls>3 && activePolls<=PXIeLaunchMaxPolls) ||
              (first==5 && seen==32 && activePolls==3))) return false;
        for (unsigned i=0;i<3;++i) {
            auto a=waiting[i],b=moving[i];
            if (a.raw || a.us>=span || arm+a.us<armed || arm+a.us>gates[source?2:1].offer ||
                b.us>=span || arm+b.us<gates[2].ack || arm+b.us>gates[3].offer ||
                (expired? b.raw!=0:b.raw<64 || b.raw>=PXIeRingStride || b.raw%8) ||
                (i && (a.us<waiting[i-1].us+settle || b.us<moving[i-1].us+settle ||
                 (!expired && b.raw<=moving[i-1].raw)))) return false;
        }
        return true;
    }
    bool ok(bool running=false,uint32_t liveFrames=0) const {
        if (liveRearm && (gated() || (!running && !liveFrames) || streamSetup==dma::missing)) return false;
        if (liveFrames && (running || gated() || streamSetup==dma::missing)) return false;
        if (gated()) return trialEcho==dma::missing && streamEcho==dma::missing &&
            streamSetup==dma::missing && gateOK(running);
        const bool stream=streamSetup!=dma::missing;
        if (stream ? !setupWord():streamEcho!=dma::missing) return false;
        if (trialEcho!=dma::missing && (running || streamSetup!=dma::missing || trialEcho!=selected))
            return false;
        const bool matched=source && before==2 && selected==0x2003 &&
            (stream ? streamSetup==0x3c076 && streamEcho==selected:trialEcho==selected) &&
            (running || released==0x3c076 || released==0x3c077);
        if (loadMask || primedUS || otherUS) return false;
        if (watch || decision || checks || detected || low || high || expired) return false;
        const unsigned count=source?steps:listenSteps;
        if (running && (end || released!=dma::missing)) return false;
        const auto latest=running ? gates[count-1].ack:end;
        // A continuous Live run has no preset length. Every published
        // frame and the final stop have separate, bounded leases.
        const uint64_t span=liveFrames ? (uint64_t(liveFrames)+2)*PXIeRollingLeaseUS:1200000000;
        if (!begin || latest<=begin || latest-begin>=span || arm<begin || arm>latest ||
            arm>UINT64_MAX-window || armed<arm || armed-arm>=window || armed>latest || confirmed!=count ||
            (!matched && !validMode(selected,true)) || (!running && !validMode(released,false)) ||
            !statusOK(waitStatus) || !statusOK(runStatus) || pins!=(running?63u:127u) ||
            quiet!=3 || samples!=3 || activePolls<3 || activePolls>PXIeLaunchMaxPolls ||
            !((first==3 && seen==40 && activePolls>3) || (first==5 && seen==32 && activePolls==3)))
            return false;
        uint64_t previous=begin;
        for (unsigned i=0;i<steps;++i) {
            const auto &g=gates[i];
            if (i>=count) {
                if (g.offer || g.ack) return false;
                continue;
            }
            if (g.offer<previous || g.ack<g.offer || g.ack>latest ||
                g.ack-g.offer>=(i?window:unsigned(PXIeLaunchSetupUS))) return false;
            previous=g.ack;
        }
        if (arm<gates[0].ack || armed>gates[1].offer || previous-arm>=window) return false;
        const uint64_t activeGate=gates[source?2:1].ack;
        for (unsigned i=0;i<3;++i) {
            const auto &a=waiting[i], &b=moving[i];
            if (a.us>=window || a.raw || arm+a.us<armed || arm+a.us>gates[1].offer ||
                b.us>=window || arm+b.us<activeGate || arm+b.us>gates[source?3:2].offer ||
                b.raw<64 || b.raw>=PXIeRingStride || b.raw%8 ||
                (i && (a.us<waiting[i-1].us+settle || b.us<moving[i-1].us+settle ||
                       b.raw<=moving[i-1].raw))) return false;
        }
        if (source) return (!echo || echo==drive) &&
            enabled>=gates[0].ack && enabled<=arm && lastWait<window &&
            arm+lastWait>=gates[1].ack && arm+lastWait<=pulse && pulsed>=pulse &&
            pulsed<=gates[2].offer && disabled>=gates[3].ack && disabled<=gates[4].offer;
        return !enabled && !pulse && !pulsed && !disabled && !echo && !lastWait;
    }
    // Two fixed pages. All times are monotonic microseconds. The six
    // latches are relative to this endpoint's ARM request.
    void encode(uint64_t id,uint64_t *v) const {
        v[0]=pair(PXIeStampAPI,gated()?marker:uint32_t(source?PXIeLaunchSource:PXIeLaunchListener));
        v[1]=id;
        for (unsigned i=0;i<steps;++i) {v[i*2+2]=gates[i].offer; v[i*2+3]=gates[i].ack;}
        v[12]=arm;v[13]=armed;v[14]=enabled;v[15]=pulse;v[16]=pulsed;v[17]=disabled;
        for (unsigned i=0;i<3;++i) {
            v[18+i]=pair(waiting[i].us,waiting[i].raw);
            v[21+i]=pair(moving[i].us,moving[i].raw);
        }
        v[24]=pair(streamSetup==dma::missing ? before:setupWord(),selected);
        v[25]=pair(released,echo);
        v[26]=pair(lastWait,waitStatus);v[27]=pair(runStatus,activePolls);
        v[28]=pair(first,seen);
        v[29]=pair(pins|(quiet<<8)|(samples<<16),confirmed);
        v[30]=begin;v[31]=end;
        if (gated()) {
            v[15]=watch;v[16]=decision;
            v[26]=pair(lastWait,waitStatus|(low<<16));
            // Both new times are zero for the listener and every passive start.
            // The lower byte remains the poll count (maximum 64).
            v[27]=pair(runStatus|(high<<16),activePolls|(primedUS<<8));
            v[28]=pair(first|(detected<<8)|(checks<<16),seen|(uint32_t(expired)<<8)|(otherUS<<9));
        }
    }
};

// Shared by the no-transfer check and the streaming acquisition. Never
// enables PCI bus mastering. Only a successfully accepted pair can leave
// start() with a running controller, a stable cursor and a disabled line.
template<class Capture,bool Source>
struct Path {
    Capture &c;
    record::Result &r;
    Receipt &e;
    PXIeBarrier *page;
    bool changed=false,driving=false,releaseTried=false,clock=false;
    uint32_t stage=0;
    Path(Capture &capture, Receipt &receipt,PXIeBarrier *gates)
        :c(capture),r(capture.r),e(receipt),page(gates) {}
    bool decoded() {
        uint16_t mode=0xffff;
        c.pci->ConfigurationRead16(4,&mode);
        return mode==2 || r.fail(Error::command);
    }
    bool allowed() {
        if (!page || !c.available() || !decoded()) return false;
        const auto now=c.timer.nowUS();
        if (now<e.begin || (e.arm && now-e.arm>=e.deadline())) return r.fail(Error::timeout);
        for (unsigned i=0;i<steps;++i) {
            const auto waiting=PXIeWaiting(page+i),released=PXIeReleased(page+i);
            if (waiting!=e.gates[i].offer || (((i<e.confirmed) || released) && released!=waiting))
                return r.fail(Error::context);
        }
        return true;
    }
    bool barrier(unsigned index) {
        if (index!=e.confirmed || index>=e.count() || !allowed()) return false;
        auto &g=e.gates[index];
        if (g.offer || PXIeReleased(page+index)) return r.fail(Error::context);
        const unsigned limit=index?e.deadline():unsigned(e.gated()?PXIeGateSetupUS:PXIeLaunchSetupUS);
        g.offer=c.timer.nowUS();
        if (!g.offer || g.offer==UINT64_MAX) return r.fail(Error::timeout);
        __atomic_store_n(&page[index].waiting,g.offer,__ATOMIC_RELEASE);
        for (unsigned n=0;n<=limit/100;++n) {
            if (!allowed()) return false;
            const auto answer=PXIeReleased(page+index);
            const auto now=c.timer.nowUS();
            if (now-g.offer>=limit) return r.fail(Error::timeout);
            if (answer==g.offer) {
                g.ack=now;
                ++e.confirmed;
                return allowed();
            }
            if (answer) return r.fail(Error::context);
            c.timer.delayUS(100);
        }
        return r.fail(Error::timeout);
    }
    bool guardPins(unsigned index,bool active) {
        if (e.pins!=(1u<<index)-1 || !decoded()) return r.fail(Error::context);
        uint32_t a=0,b=0,value=0;
        if (!c.get(pfi0,a) || !c.get(pfi1,b) || !c.get(line,value) || a || b ||
            (active && Source ? (value && value!=drive) : value!=0)) return r.fail(Error::unsafe);
        if (index==2) e.echo=value;
        if (active && Source && value!=e.echo) return r.fail(Error::mode);
        e.pins|=1u<<index;
        return true;
    }
    bool select() {return select([]{return false;});}
    template<class Preload> bool select(Preload preload,uint32_t *setup=nullptr,bool trial=false) {
        stage=1;
        const bool pulseStream=setup && !trial;
        if (!page || e.begin || !c.available() || e.trialEcho!=dma::missing || e.streamEcho!=dma::missing ||
            (e.liveRearm && (!pulseStream || !r.rearmed)) ||
            (pulseStream && (setup!=&e.streamSetup || e.gated())) ||
            (trial && (!setup || e.gated() || e.streamSetup!=dma::missing)))
            return r.fail(Error::context);
        e.source=Source;
        e.begin=c.timer.nowUS();
        if (!e.begin || !allowed() || !guardPins(0,false)) return r.fail(Error::unsafe);
        if (setup) {
            if (e.gated() || *setup!=dma::missing || !c.get(input,*setup) ||
                !e.setupMatches(*setup)) return r.fail(Error::unsafe);
        } else if (!c.get(input,e.before) || !cold(e.before)) return r.fail(Error::unsafe);
        if constexpr (Source) if (e.internalStep()) {
            if (e.primedUS || e.otherUS || e.loadMask || !preload()) return r.fail(Error::context);
            const auto elapsed=c.timer.nowUS()-e.begin;
            if (elapsed<60000 || elapsed>=100000 || !allowed()) return r.fail(Error::timeout);
            e.primedUS=uint32_t(elapsed);
        }
        changed=true;
        if (e.gated() && Source) {
            if (!checkClock(PXIeClockControl) || !c.put(input,0x10000) || !c.put(input,0x10148)) return false;
            clock=true;
            if (!c.put(0x20e00,PXIeClockControl|0x100) || !checkClock(PXIeClockControl|0x100) ||
                !c.put(input,0x450148)) return false;
        } else {
            if (!c.put(input,Source?0x18000u:0x10000u) || !c.put(input,Source?0x18100u:listen)) return false;
            // Resolve the start selector before enabling A's only transmitter.
            if constexpr (Source) if (!c.put(input,exported)) return false;
        }
        stage=2;
        if (!c.get(input,e.selected) ||
            !(setup ? e.pulseSelection(*setup,e.selected) : e.validMode(e.selected,true)) ||
            !guardPins(1,false)) return r.fail(Error::mode);
        // Neither endpoint has offered gate 0 yet. An unstable source or
        // receiver stops the joint trial before either one can arm.
        if (trial && (!c.get(input,e.trialEcho) || !e.checkedTrial(*setup))) return r.fail(Error::mode);
        if (pulseStream && (!c.get(input,e.streamEcho) || !e.setupWord())) return r.fail(Error::mode);
        return true;
    }
    bool latch(uint32_t &state) {
        if (!allowed() || !c.put(0x20184,0x28) || !c.get(0x201a0,state) ||
            (state!=10 && !c.put(0x20184,8))) return false;
        return true;
    }
    bool stoppedCursor(Latch &point) {
        uint32_t state=0;
        uint64_t raw=0,count=0;
        if (!latch(state) || state!=2 || !c.counts(raw,count) || raw || count ||
            !c.get(0x201f8,e.waitStatus) || !statusOK(e.waitStatus)) return r.fail(Error::state);
        point={uint32_t(c.timer.nowUS()-e.arm),0};
        return allowed();
    }
    bool turnOff() {
        if constexpr (!Source) return true;
        if (releaseTried) return !driving;
        if (!driving) return true;
        releaseTried=true;
        if (!decoded() || !c.put(line,0x20) || !c.put(line,0)) return r.fail(Error::restore);
        uint32_t off=dma::missing;
        if (!c.get(line,off) || off) return r.fail(Error::restore);
        e.disabled=c.timer.nowUS();
        driving=false;
        return true;
    }
    bool checkClock(uint32_t expected) {
        uint32_t x=dma::missing;
        return (c.get(0x20e00,x) && x==expected) || r.fail(Error::mode);
    }
    // B can only select the backplane input. A changes bias only for
    // the explicitly marked internal check. Neither writes a start pulse.
    template<class Center> bool watchEdge(Center center) {
        e.watch=c.timer.nowUS();
        while (e.checks<PXIeRingGatePolls) {
            if (e.internalStep() && e.checks<2) {
                const auto a=c.timer.nowUS();
                if (!e.primedUS || !allowed() || a-e.arm>=e.deadline()) return r.fail(Error::context);
                if (e.checks) e.otherUS=uint32_t(a-e.arm);
                if (!center(e.checks) || c.timer.nowUS()-a<30000 || !allowed())
                    return r.fail(Error::state);
            }
            c.timer.delayUS(PXIeRingGateSpacingUS);
            uint32_t state=0;
            if (!latch(state)) return false;
            ++e.checks;
            e.detected=state;
            if (e.internalStep() && e.checks==1 && state!=2) return r.fail(Error::state);
            if (state!=2) {
                if (state!=3 && state!=5) return r.fail(Error::state);
                break;
            }
            uint64_t raw=0,events=0;
            uint32_t status=0;
            if (!c.counts(raw,events) || raw || events || !c.get(0x201f8,status) || !record::inputMatches(status,e.loadMask))
                return r.fail(Error::count);
        }
        e.decision=c.timer.nowUS();
        e.expired=e.detected==2;
        return allowed();
    }
    template<class Center> bool gatedStart(Center center) {
        stage=3;
        if (!changed || !e.gated() || !barrier(0)) return false;
        if constexpr (Source) {
            driving=true;
            if (!c.put(line,drive)) return false;
            e.enabled=c.timer.nowUS();
        }
        if (!guardPins(2,true) || (Source && !barrier(1)) || !allowed()) return false;
        e.arm=c.timer.nowUS();
        if (!c.arm()) return false;
        e.armed=c.timer.nowUS();
        stage=4;
        for (;e.quiet<3;++e.quiet) {
            if (e.quiet) c.timer.delayUS(settle);
            if (!stoppedCursor(e.waiting[e.quiet]) || !record::inputMatches(e.waitStatus,e.loadMask)) return r.fail(Error::state);
        }
        if (!barrier(Source?2:1) || !guardPins(3,true)) return false;
        Latch last{};
        if (!stoppedCursor(last) || !record::inputMatches(e.waitStatus,e.loadMask)) return r.fail(Error::state);
        e.lastWait=last.us;
        stage=5;
        if constexpr (Source) {
            if (!watchEdge(center)) return false;
        } else if (!barrier(2)) return false;
        stage=6;
        // A and B decide independently from their hardware state. Turn 2
        // is withheld unless the host has two valid, active receipts.
        while (e.samples<3) {
            uint32_t state=0;
            if (e.activePolls>=PXIeLaunchMaxPolls || !latch(state)) return r.fail(Error::timeout);
            if (!e.activePolls++) {
                e.first=state;
                if constexpr (!Source) e.expired=state==2;
            }
            if (e.expired ? state!=2:(state!=5 && (state!=3 || e.samples))) return r.fail(Error::state);
            e.seen|=1u<<state;
            if (state==3) {c.timer.delayUS(250);continue;}
            uint64_t raw=0,events=0;
            if (!c.counts(raw,events) || events || !c.get(0x201f8,e.runStatus) || !record::inputMatches(e.runStatus,e.loadMask) ||
                (e.expired ? raw!=0:raw<64 || raw>=PXIeRingStride || raw%8 ||
                 (e.samples && raw<=e.moving[e.samples-1].raw))) return r.fail(Error::count);
            const auto us=c.timer.nowUS()-e.arm;
            if (us>=e.deadline()) return r.fail(Error::timeout);
            e.moving[e.samples++]={uint32_t(us),uint32_t(raw)};
            if (e.samples!=3) c.timer.delayUS(settle);
        }
        stage=7;
        if (!guardPins(4,true) || !barrier(3) || !turnOff() || !guardPins(5,false)) return false;
        if constexpr (Source) if (!barrier(4)) return false;
        stage=8;
        return allowed() && e.gateOK(true);
    }
    bool start() {return start([](unsigned){return false;});}
    template<class Center> bool start(Center center,uint64_t previousStop=0) {
        if (previousStop && (e.gated() || e.streamSetup==dma::missing)) return r.fail(Error::context);
        if (e.gated()) return gatedStart(center);
        stage=3;
        if (!changed || !barrier(0)) return false;
        if constexpr (Source) {
            // Only A can reach this store. B cannot arm until A is
            // holding its selected, quiet start output and waiting at 1.
            if (!c.put(line,drive)) return false;
            driving=true;
            e.enabled=c.timer.nowUS();
        }
        if (!guardPins(2,true) || !allowed()) return false;
        e.arm=c.timer.nowUS();
        if (!c.arm(0,0,previousStop)) return false;
        e.armed=c.timer.nowUS();
        stage=4;
        for (;e.quiet<3;++e.quiet) {
            if (e.quiet) c.timer.delayUS(settle);
            if (!stoppedCursor(e.waiting[e.quiet])) return false;
            if (e.quiet && e.waiting[e.quiet].us<e.waiting[e.quiet-1].us+settle)
                return r.fail(Error::timeout);
        }
        if (!barrier(1) || !guardPins(3,true)) return false;
        stage=5;
        if constexpr (Source) {
            Latch latest{};
            if (!stoppedCursor(latest)) return false;
            e.lastWait=latest.us;
            e.pulse=c.timer.nowUS();
            if (!c.put(input,0x454100) || !c.put(input,exported)) return false;
            e.pulsed=c.timer.nowUS();
            if (!barrier(2)) return false;
        }
        stage=6;
        while (e.samples<3) {
            uint32_t state=0;
            if (e.activePolls>=PXIeLaunchMaxPolls || !latch(state)) return r.fail(Error::timeout);
            if (state!=5 && (state!=3 || e.samples)) return r.fail(Error::state);
            if (!e.activePolls++) e.first=state;
            e.seen|=1u<<state;
            if (state==3) {c.timer.delayUS(250);continue;}
            uint64_t raw=0,done=0;
            if (!c.counts(raw,done) || raw<64 || raw>=PXIeRingStride || raw%8 || done ||
                !c.get(0x201f8,e.runStatus) || !statusOK(e.runStatus)) return r.fail(Error::count);
            const auto us=c.timer.nowUS()-e.arm;
            if (us>=window || (e.samples && (us<e.moving[e.samples-1].us+settle ||
                raw<=e.moving[e.samples-1].raw))) return r.fail(Error::count);
            e.moving[e.samples++]={uint32_t(us),uint32_t(raw)};
            if (e.samples!=3) c.timer.delayUS(settle);
        }
        stage=7;
        if (!guardPins(4,true) || !barrier(Source?3:2)) return false;
        if (!turnOff() || !guardPins(5,false)) return false;
        if constexpr (Source) if (!barrier(4)) return false;
        stage=8;
        return allowed();
    }
    // Disable the sole transmitter even if the peer left early. On loss
    // of connectivity, do not submit additional BAR transactions.
    void abortDrive() {
        if (driving && !c.lost) {
            c.cleaning=true;
            c.cleanupStart=c.timer.nowUS();
            if (!turnOff()) r.fail(Error::restore);
        }
    }
    bool restore(uint32_t liveFrames=0) {
        if (!changed || c.lost || !decoded() || !(r.flags&record::idle) || driving)
            return r.fail(Error::restore);
        changed=false;
        if (clock && (!c.put(0x20e00,PXIeClockControl) || !checkClock(PXIeClockControl))) return r.fail(Error::restore);
        if (!c.put(input,Source?(e.gated()?0x450048u:0x458000u):0x10008u) || !c.put(input,0x4000) ||
            !c.get(input,e.released) || !e.validMode(e.released,false))
            return r.fail(Error::restore);
        if (stage!=8) {
            uint32_t off=dma::missing;
            if (!c.get(line,off) || off) r.fail(Error::restore);
            return false;
        }
        if (!guardPins(6,false)) return false;
        e.end=c.timer.nowUS();
        stage=9;
        return e.ok(false,liveFrames) || r.fail(Error::restore);
    }
};

struct Report {
    record::Result control{};
    Receipt start{};
    uint32_t afterSetup=dma::missing;
    unsigned stage=0;
    bool published=false;
    bool passed() const {
        const auto &r=control;
        return r.finished && r.attempted && r.error==Error::none && !r.code && stage==10 &&
            start.checkedTrial(afterSetup) && start.ok() && r.elapsed<350000 && r.elapsed>=start.end-start.begin &&
            r.flags==live::required && r.stoppedMask==0xffff && r.afterMask==0xffff &&
            !r.initialRaw && !r.initialRecords && !r.rearmed && r.ratio==6250 &&
            !r.pulses() && !r.emitted && r.sources==4 && r.routeTrace==15 && !r.biasTrace &&
            r.before==1 && r.finalState==1 && r.oldControl==r.finalControl &&
            r.oldEvent==r.finalEvent && r.raw>=start.moving[2].raw && r.raw<PXIeRingStride &&
            r.raw==r.afterRaw && !(r.raw%8) && !r.records && !r.afterRecords &&
            r.memoryStatus==0xd3 && r.writes>0 && r.writes<=1024 && r.reads>0 && r.reads<=2048;
    }
    bool page(uint64_t method,uint64_t id,uint64_t *out) const {
        if (!id || !out || !passed() || method<PXIeLaunchBegin || method>PXIeLaunchStop) return false;
        if (method!=PXIeLaunchStop) {
            uint64_t data[32]{};
            start.encode(id,data);
            for (unsigned i=0;i<16;++i) out[i]=data[(method==PXIeLaunchTimes?16:0)+i];
        } else {
            const auto &r=control;
            out[0]=pair(PXIeStampAPI,start.source?PXIeLaunchSource:PXIeLaunchListener);
            out[1]=id;out[2]=pair(r.flags,r.elapsed);out[3]=pair(r.reads,r.writes);
            out[4]=pair(r.stoppedMask,r.afterMask);
            out[5]=pair(r.oldControl,r.finalControl);out[6]=pair(r.oldEvent,r.finalEvent);
            out[7]=pair(r.ratio,r.memoryStatus);out[8]=pair(r.before,r.finalState);
            out[9]=r.raw;out[10]=r.afterRaw;out[11]=r.records;out[12]=r.afterRecords;
            out[13]=pair(r.routeTrace,r.sources);
            // passed() still requires zero initial raw bytes and records.
            // The third page belongs only to the no-DMA check. The first
            // reading is in word 24. Preserve the independent second one.
            out[14]=pair(afterSetup,PXIeLaunchConfirmTag|start.trialEcho);
            out[15]=pair(r.emitted,stage);
        }
        return true;
    }
};
inline bool permits(const Report *e,uint64_t op) {
    if (!e) return op<PXIeLaunchQuery || op>PXIeLaunchStop;
    if (op==PXIeTopazQuery) return true;
    return e->published && e->passed() && (op==PXIeTopazRecheck ||
        (op>=PXIeLaunchQuery && op<=PXIeLaunchStop) || op==PXIeCalibrationQuery ||
        (op>=PXIeCalibrationFirst && op<PXIeCalibrationFirst+PXIeCalibrationPages));
}

// The setup sequence writes 0x4000 to the START selector. Record its
// cold status before that write, independently of the later readback.
template<class Capture>
bool prepareSelector(Capture &c,uint32_t &before,record::Result &r,bool liveRearm=false) {
    if (before!=dma::missing) return r.fail(Error::context);
    if (!c.preflight()) return false;
    if (!c.get(input,before) || (liveRearm ? (!r.rearmed || before!=0x3c076):!cold(before)))
        return r.fail(Error::unsafe);
    if (!c.setup()) return false;
    r.stage=record::Stage::arm;
    uint32_t state=0;
    return c.stop(state,true);
}

template<class Capture>
bool preparePulse(Capture &c,Receipt &e,record::Result &r,bool liveRearm=false) {
    if (e.streamSetup!=dma::missing || e.gated() || e.liveRearm) return r.fail(Error::context);
    e.liveRearm=liveRearm;
    return prepareSelector(c,e.before,r,liveRearm);
}

// Scope of the first trial: no front-end change, no timestamp or waveform
// DMA. Validate both stopped cursors and restore PCI command on every exit.
template<class PCI,class Timer,bool Source>
struct Trial {
    using Capture=record::Capture<PCI,Timer,true,true,record::Layout::ring,5000>;
    static_assert(Capture::rate==6250 && !Capture::offsetStep && !Capture::usePattern);
    Capture c;
    Report &e;
    record::Result &r;
    Path<Capture,Source> path;
    Trial(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,Report &report,PXIeBarrier *page):
        c{pci,bar,timer,report.control,online},e(report),r(report.control),path(c,e.start,page) {}
    bool command(uint16_t expected) {
        uint16_t word=0xffff;
        c.pci->ConfigurationRead16(4,&word);
        return word==expected;
    }
    bool prepare() {return preparePulse(c,e.start,r);}
    void run(bool valid) {
        if (!r.begin()) return;
        c.start=c.timer.nowUS();
        if (!valid || !c.online || !path.page || !c.available() || !command(0)) {
            r.fail(Error::context);
        } else {
            c.pci->ConfigurationWrite16(4,2);
            bool ok=false;
            if (command(2)) {
                ok=path.allowed() && prepare() && path.select([]{return false;},&e.afterSetup,true) && path.start();
                if (!ok) r.fail(Error::context);
                path.abortDrive();
                if (!c.lost && command(2)) {
                    c.cleanup();
                    if (path.changed && !path.restore()) r.fail(Error::restore);
                    if (ok && (r.flags&record::healthy) &&
                        c.counts(r.raw,r.records) && c.counts(r.afterRaw,r.afterRecords) &&
                        path.stage==9 && !path.driving) path.stage=10;
                } else r.fail(Error::cleanup);
            } else r.fail(Error::decode);
            c.pci->ConfigurationWrite16(4,0);
            if (command(0)) r.flags|=record::restored;
            else r.fail(Error::restore);
        }
        const uint64_t us=c.timer.nowUS()-c.start;
        r.elapsed=us>UINT32_MAX?UINT32_MAX:uint32_t(us);
        r.finished=true;r.stage=record::Stage::final;
        e.stage=path.stage;
        if (!e.passed()) r.fail(Error::count);
    }
};

} // namespace topaz::launch
