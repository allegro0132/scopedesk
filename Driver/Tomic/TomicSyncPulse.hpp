#pragma once
#include "../DMA/DMAEvents.hpp"
#include "../DMA/FiniteRecord.hpp"
#include "TomicLivePhase.hpp"
#include "TomicPassive.hpp"
#include "TomicSyncGate.hpp"

// Fixed, disconnected Topaz clock-pulse metrology. No arbitrary selector,
// text address, waveform window, phase or caller DMA page. Only the
// shared test exports Clock10Pulse once over the reserved PXI_Trig0.
// Keep this off the normal Live path: ordinary REF requires tags 3 == 7.
namespace topaz::clockPulse {
namespace link=dma::link;
using record::Error;
constexpr uint32_t limit=64;
constexpr uint32_t clockIdle=0x10df,clockTDC=0x12df,rx=0x20a58;
// Crosspoint 37 (MRU selector 26) is distinct from the TClk controller.
constexpr uint32_t armInput=0x20a08,armLocal=2,armLine=8;
static_assert(PXIeClockControl==clockIdle);

struct Token {
    uint64_t wire;
    uint32_t sequence() const { return uint32_t(wire>>32); }
    uint32_t index() const { return uint32_t(wire)&65535; }
    uint32_t role() const {
        return (wire&0xffff0000u)==PXIeSyncPulseTx ? PXIeLiveBusSource:
               (wire&0xffff0000u)==PXIeSyncPulseRx ? PXIeLiveBusListener:0;
    }
    bool valid() const {
        return sequence() && index() && index()<=limit &&
            (role() || uint32_t(wire)==(PXIeSyncPulseTag|index()));
    }
};
struct Session {
    uint32_t sequence=0,index=0,armEcho=UINT32_MAX;
    uint64_t pending=0,reference=0;
    uint32_t route=0,listenEcho=UINT32_MAX,outputEcho=UINT32_MAX;
    // Completing 33 pulses advances at most one diagnostic checkpoint.
    // A new phase sequence, binding or extra pulse cannot inherit it.
    uint64_t phaseSession=0;
    uint32_t checkpoint=0,priorOrdinal=0,priorCode=0;
    // A terminal set may follow either correction. The 128 new
    // single-segment pairs exercise both batches at the same code.
    // A phase move or an extra record invalidates this checkpoint.
    bool terminal(const oscillator::live::Session &o) const {
        return o.step==4 && (checkpoint==3 || checkpoint==4) && priorOrdinal &&
            o.ordinal>priorOrdinal && o.ordinal-priorOrdinal==128 && o.current==priorCode;
    }
    bool next(const oscillator::live::Session &o) const {
        return o.step==4 ? terminal(o) : o.checkpoint()==checkpoint+1;
    }
    bool witnessed(const oscillator::live::Session &o) const {
        return !pending && route==o.role && phaseSession && phaseSession==o.sessionUS &&
            ((o.step>=1 && o.step<=4) || o.step==6) && (o.step==4 ? 5u:o.checkpoint())==checkpoint &&
            priorOrdinal==o.ordinal && priorCode==o.current && index==33 &&
            o.sequence==sequence && o.reference<reference;
    }
    void accepted(const oscillator::live::Session &o) {
        if (index==1) {
            if (o.step==1 || !route || phaseSession!=o.sessionUS || !next(o)) checkpoint=0;
            phaseSession=o.sessionUS;
        }
        if (index==33 && route==o.role && phaseSession && phaseSession==o.sessionUS && next(o)) {
            checkpoint=o.step==4 ? 5u:o.checkpoint();
            priorOrdinal=o.ordinal;
            priorCode=o.current;
        }
        if (index>33) checkpoint=0;
    }
    bool checking(Token t,const oscillator::live::Session &o) const {
        return (o.step==3 || o.step==6 || o.step==4) && t.role() && t.role()==o.role && t.index()<=33 &&
            next(o) && route==o.role && phaseSession && phaseSession==o.sessionUS &&
            (o.sequence==sequence || (o.sequence>sequence && o.sequence-sequence==1 &&
             index==33 && o.reference>reference));
    }
    template<class Journal>
    bool accepts(Token t,const oscillator::live::Session &o,const Journal &j) const {
        return !pending && t.valid() && o.sequence==t.sequence() && o.sequence>=sequence &&
            (!t.role() || o.role==t.role()) && (o.sequence!=sequence || route==t.role()) &&
            t.index()==(o.sequence==sequence ? index+1u:1u) && o.active() && (o.step<=2 || checking(t,o)) && !o.pending &&
            o.current && o.current<65535 && o.ordinal && o.ordinal==j.ordinal &&
            j.pending && j.stopped.fromRef && !j.stopped.fromPair && !j.stopped.raw &&
            j.stopped.records==1 && j.stopped.matches(0,1) && !j.pairStamp && !j.pinPairStamp &&
            o.reference && j.lastReference==o.reference && j.acceptedBus &&
            (o.role==PXIeLiveBusSource || o.role==PXIeLiveBusListener) &&
            j.diagnosticBus==(o.role==PXIeLiveBusSource) &&
            pxieLiveBusRole(j.acceptedBus)==o.role && j.busListener && j.busReadyUS &&
            pxieInternalClockRoute(o.role,j.acceptedBus) && (t.role() || pxieLiveIOBand(j.acceptedBus)==20);
    }
    uint64_t prior(uint64_t latest) const {return reference>latest ? reference:latest;}
    bool finish(Token t,uint64_t start,uint64_t next) {
        if (!pending || pending!=t.wire || !t.valid() || start<=reference || next<=start) return false;
        sequence=t.sequence();route=t.role();index=t.index();reference=next;pending=0;
        return true;
    }
};

// k8844 -> k1215. SYNC is tag 7, REF is tag 3. k1215 does NOT
// subtract the free-running coarse component of the raw TDC word.
struct Reading {
    uint64_t start=0,ref=0,sync=0,tdc=0,stop=0;
    uint32_t width=0;
    int32_t units=0;
    bool parse(const uint64_t *words,unsigned count,PXIeTomicTDC cal,uint64_t previous) {
        if (!words || count!=5 || width || !previous || cal.minCode<60 ||
            cal.maxCode>200 || cal.minCode>=cal.maxCode) return false;
        uint64_t v[8]{};
        unsigned mask=0;
        for (unsigned i=0;i<5;++i) {
            const auto tag=words[i]>>61;
            if (v[tag] || !(0xbc&(1u<<tag))) return false;
            v[tag]=words[i]&((1ull<<61)-1);
            if (!v[tag]) return false;
            mask|=1u<<tag;
        }
        // Pulse-mode stop length follows SYNC, not the earlier raw REF.
        // P3 reported SYNC minus REF = 195 and a 68-tick trail. Keep
        // both within the observation budget and reject skew beyond the
        // bounded test window. Normal Live still requires coincident tags.
        if (mask!=0xbc || v[2]<=previous || v[3]<=v[2] || v[7]<=v[2] ||
            v[3]-v[2]>3125000 || v[7]-v[2]>3125000 || v[7]+256<v[3] || v[7]>v[3]+256 ||
            !pxieTomicReferenceOK(v[5],v[3],1) || v[4]<v[7]-v[2]+66 ||
            v[4]>v[7]-v[2]+74) return false;
        start=v[2];ref=v[3];stop=v[4];tdc=v[5];sync=v[7];
        width=cal.maxCode-cal.minCode;
        const auto phase=uint32_t(tdc>>8)&15;
        const auto code=uint32_t(tdc)&255;
        const auto clipped=code<cal.minCode ? cal.minCode:code>cal.maxCode ? cal.maxCode:code;
        units=int32_t((int64_t(sync)-int64_t(ref))*16-int64_t(phase))*int32_t(width)+
            int32_t(clipped-cal.minCode);
        return true;
    }
};

template<class PCI,class Timer>
struct Probe final : dma::EventBatch<1> {
    using Batch=dma::EventBatch<1>;
    using Capture=record::Capture<PCI,Timer,true,true,record::Layout::shared,1000,true,1>;
    record::Result r{};
    Capture c;
    PXIeTomicTDC cal{};
    Reading reading{};
    Gate bridge{};
    analog::passive::ListenerLatch latch{};
    uint32_t polling() const {
        return r.polls|(latch.after<<16)|(latch.elapsedUS<<20);
    }
    uint32_t expectedTX=UINT32_MAX;
    uint32_t selector() const {return bridge.listener()?armLine:armLocal;}
    bool pins() {
        return bridge.paired() ? bridge.active(c) && check(0x20a30,0) && check(0x20a34,0):outputsOff();
    }
    uint32_t stage=0,priorStatus=0,statusWord=0,ackPolls=0,activeRX=0,finalRX=0;
    uint64_t previous=0;
    uint32_t dividerWrites=0,dividerAcks=0,dividerStatus=0,pulseStatus=0,captureStatus=0;
    // Diagnostic classifications only. Never publish a raw device cursor.
    uint32_t countProof=0;
    bool programmed=false,cleared=false;
    uint32_t routeProof=0,armBefore=0,armActive=0,armAfter=0,expectedArm=UINT32_MAX;
    bool entered=false,mux=false,clock=false,select=false,mode=false;
    bool issued=false,pulsed=false,released=false,clean=false;
    Probe(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online):c{pci,bar,timer,r,online} {
        deferred=true;
        liveHandoff=true;
    }
    bool ack() {
        // k10865 waits only for bit 23. Do not replay a status word.
        return c.waitFor(0x20914,0x800000,0,statusWord,ackPolls,Error::timeout);
    }
    bool check(uint32_t at,uint32_t expected) {
        uint32_t v=0;
        return c.get(at,v) && v==expected;
    }
    bool observeDivider(unsigned index) {
        // k10851 reads the two high bits here. They are observations only.
        // Keep them separate from the command acknowledgement in 0x20914.
        uint32_t word=0;
        if (index>3 || !c.get(0x20910,word)) return false;
        dividerStatus|=(4u|(word>>30))<<(index*4);
        return true;
    }
    bool outputsOff() {
        return check(0x20a10,0) && check(0x20a30,0) && check(0x20a34,0);
    }
    bool idle(uint32_t &value) {
        return check(0x20e00,clockIdle) && outputsOff() && check(0x20b1c,0) &&
            c.get(rx,value) && value==0x3c076 && check(0x20e08,0x80000440) && ack();
    }
    // Scope 26.8 k10850(125), k10867, k10866. Only this fixed divider is
    // permitted. The divider registers are shadowed commands. Confirm the
    // busy bit after each operation instead of treating them as readback.
    // The two fields in 0x20908 share a single commit and two checks.
    bool divider(bool enabling) {
        const unsigned n=enabling ? 0u:6u;
        auto write=[&](unsigned which,uint32_t offset,uint32_t value) {
            if (!c.put(offset,value)) return false;
            dividerWrites|=1u<<(n+which);
            if (!ack()) return false;
            dividerAcks|=1u<<(n+which);
            return true;
        };
        bool ok=write(0,0x20910,1);
        if (ok) ok=write(1,0x20900,enabling ? 30:0) &&
            write(2,0x20904,enabling ? 25:0) && ack() &&
            write(3,0x20908,enabling ? 0x704:0);
        if (!write(4,0x20910,0x100)) ok=false;
        if (enabling && !ok) return false;
        return write(5,0x20910,enabling ? 2:0x200) && ok;
    }
    bool install() {
        if (!c.put(armInput,selector())) return false;
        routeProof|=2;
        // On P3 this crosspoint read back zero immediately after a write
        // of 2. Pin the observation for this binding, including pulses
        // across phase changes. Neither value proves delivery of an edge.
        if (!c.get(armInput,armActive) || (armActive && armActive!=selector()) ||
            (expectedArm!=UINT32_MAX && armActive!=expectedArm) || !outputsOff()) return false;
        routeProof|=4;
        programmed=divider(true);
        if (!programmed || !observeDivider(1)) return false;
        // k803 uses a fixed input and special timestamp geometry.
        // Leave the two high-impedance analog paths and DACs alone.
        if (!c.template setup<true>(true)) return false;
        r.stage=record::Stage::arm;
        if (!c.put(0x20e0c,0x20002c) || !c.put(rx,0)) return false;
        mux=true;
        if (!c.put(0x20b1c,15) || !c.put(rx,0x7000)) return false;
        clock=true;
        if (!c.put(0x20e00,clockTDC) || !check(0x20e00,clockTDC) ||
            !c.put(rx,0x207048) || !c.put(0x20b1c,0x6000f) ||
            !outputsOff() || !c.get(rx,activeRX) || !ack()) return false;
        select=true;
        if (!c.put(0x20914,2) || !ack()) return false;
        mode=true;
        return c.put(0x20184,0x20004) && c.stop(r.before,true) && outputsOff();
    }
    template<class IO> bool rendezvous(IO &io,unsigned step) {
        return io.command(2) && bridge.wait(c.timer,step,[&](){
            return c.available() && io.backend.online();
        }) && io.command(2);
    }
    template<class IO> bool observe(IO &io) {
        if (bridge.paired()) {
            // Neither controller is armed while the only transmitter is
            // enabled. Recheck both idle PFI outputs before either arm.
            if (!rendezvous(io,0) || !outputsOff() || !bridge.enable(c) ||
                (expectedTX!=UINT32_MAX && bridge.echo!=expectedTX) || !pins() ||
                !rendezvous(io,1) || !pins()) return r.fail(Error::mode);
        }
        if (!io.command(2) || !io.backend.online() || !c.arm()) return false;
        unsigned ready=0;
        const auto start=c.timer.nowUS();
        auto read=[&]() {
            return io.command(2) && c.put(0x20184,0x28) && c.get(0x201a0,r.state) &&
                (r.state==10 || c.put(0x20184,8));
        };
        for (unsigned i=0;i<128 && c.timer.nowUS()-start<20000;++i) {
            if (!read()) return false;
            if (r.state==14) {
                // A receiver can be sampled during the transition to 10.
                // Release the snapshot, not the arm. No second clock pulse
                // and no DMA credit until both state and counts agree.
                const bool ticket=bridge.listener() && pulsed && !issued && ready==2 &&
                    countProof==1 && bridge.passed==3 && bridge.intact() && pins();
                if (!latch.resolve(r.state,ticket,start,20000,c.timer,read))
                    return r.fail(Error::state);
            }
            if ((!pulsed && r.state!=3 && r.state!=5) ||
                (pulsed && r.state!=5 && r.state!=6 && r.state!=10)) return r.fail(Error::state);
            if (!r.polls++) r.first=r.state;
            r.seen|=1u<<r.state;
            if (r.state==10) {
                if (!pulsed || !c.counts(r.raw,r.records)) return r.fail(Error::count);
                countProof|=2u | (!r.raw ? 4u:0u) | (r.records==1 ? 8u:0u);
                if (countProof!=15 || !c.get(0x201f8,captureStatus) || captureStatus!=0xc03 ||
                    c.timer.nowUS()-start>=20000) return r.fail(Error::count);
                r.status=captureStatus;
                r.flags|=record::complete;
                return true;
            }
            if (!pulsed && r.state==5 && ++ready==2) {
                uint64_t raw=0,records=0;
                if (preArmCredit || zeroCreditChecks!=3 || !c.counts(raw,records) ||
                    records || raw<64 || raw%8 || raw>=PXIeCrossStride ||
                    !pins() || !check(0x20e00,clockTDC) || !io.command(2))
                    return r.fail(Error::count);
                countProof=1;
                // NI request 0x42e dispatches k10854 alone. Do not reopen
                // the divider or reset its epoch once the receiver is ready.
                if (!check(armInput,armActive)) return r.fail(Error::mode);
                routeProof|=8;
                stage=5;
                if (bridge.paired()) {
                    if (!rendezvous(io,2) || !pins() || !check(armInput,armActive) ||
                        !check(0x20e00,clockTDC) || c.timer.nowUS()-start>=12000)
                        return r.fail(Error::mode);
                    // Only the source can still insist on zero records.
                    // Once the host releases both, the listener can finish
                    // before its thread next runs.
                    if (bridge.source() && (!c.counts(raw,records) || records || raw<64 || raw%8 ||
                        raw>=PXIeCrossStride || !bridge.intact())) return r.fail(Error::count);
                }
                if (!bridge.listener()) {
                    if (!c.put(0x20914,0x80)) return false;
                    issued=true;
                }
                pulsed=true;
                if (!ack() || !observeDivider(2)) return false;
                pulseStatus=statusWord;
                stage=6;
            } else if (!pulsed && ready && r.state!=5) return r.fail(Error::state);
            c.timer.delayUS(50);
        }
        return r.fail(Error::timeout);
    }
    bool disarm() {
        if (routeProof&32u) return (routeProof&64u)!=0;
        if (c.lost || !(routeProof&2u) || !c.put(armInput,0)) return false;
        routeProof|=32;
        if (!c.get(armInput,armAfter) || armAfter) return false;
        routeProof|=64;
        return true;
    }
    bool disconnect() {
        bool ok=bridge.drop(c);
        if (!disarm()) ok=false;
        if (!c.lost && bridge.paired() && !bridge.clear(c)) ok=false;
        return ok;
    }
    template<class IO> bool configure(IO &io) {
        stage=1;
        if (entered || !bridge.fresh() || !io.command(2) || !inspect(io) || !c.preflight() ||
            r.oldEvent!=eventOld || r.oldControl!=timingOld || !idle(finalRX) || !observeDivider(0))
            return r.fail(Error::unsafe);
        if (!c.get(armInput,armBefore) || armBefore) return r.fail(Error::unsafe);
        routeProof=1;
        priorStatus=statusWord;
        entered=true;
        stage=2;
        if (!install()) return r.fail(Error::mode);
        stage=3;
        if (!io.command(2) || !prepareStream(io) || !queueEarly(io)) return false;
        stage=4;
        hostBeginUS=io.timer.nowUS();
        if (!observe(io) || !c.pending || !confirmComplete(io) || statusAtCompletion!=0xc03 ||
            !pins() || !check(0x20e00,clockTDC) || !ack()) return r.fail(Error::status);
        if (!check(armInput,armActive)) return r.fail(Error::mode);
        routeProof|=16;
        if (bridge.paired()) {
            // No data is granted until both independent controllers
            // confirm completion and the backplane path is released.
            if (!rendezvous(io,3) || !pins() || !disconnect() || !outputsOff() ||
                !rendezvous(io,4) || !outputsOff() || !bridge.sealed())
                return r.fail(Error::restore);
        }
        stage=7;
        return true;
    }
    template<class IO> bool transfer(IO &io) {
        if (stage!=7 || !bridge.sealed() || !pulsed || !controllerHeld || zeroCreditChecks!=4 ||
            baselineChecks!=2 || preArmCredit || !c.pending || !(r.flags&record::complete) ||
            !io.command(6) || !grant(io) || !collect(io)) return false;
        hostEndUS=io.timer.nowUS();
        stage=8;
        return true;
    }
    template<class IO> bool restore(IO &io) {
        if (!io.command(2) || !io.backend.online() || c.lost || bus.fault==link::Fault::disconnect)
            return false;
        if (entered) {
            if (controllerHeld && !c.finishCapture()) r.fail(Error::cleanup);
            c.cleanup([&](bool stopped) {
                // The pulse enable and detector selection have independent
                // releases. Continue cleanup after a failed verification.
                bool ok=stopped;
                if (!c.lost && !bridge.drop(c)) ok=false;
                if (select) ok=c.put(0x20914,0x200) && ack() && ok;
                if (clock) ok=c.put(0x20e00,clockIdle) && ok;
                if (mux) ok=c.put(0x20b1c,0) && ok;
                if (mode && stopped) ok=c.put(0x20184,0x10004) && ok;
                if (!c.lost && (dividerWrites&0x3f)) cleared=divider(false);
                if (!c.lost && (routeProof&2u) && !disconnect()) ok=false;
                return (routeProof&96u)==96u && (cleared || !dividerWrites) && ok;
            });
            released=(!bridge.attempted || (bridge.dropped && bridge.cleared && (bridge.proof&12)==12)) &&
                (routeProof&96u)==96u && (cleared || !dividerWrites) &&
                !c.lost && io.command(2) && idle(finalRX) && observeDivider(3);
            if (!released) r.fail(Error::cleanup);
        }
        if (c.lost || !io.backend.online()) return false;
        clean=Batch::restore(io);
        return clean;
    }
    // A failed geometry check can report only bounded relative counters
    // from a fully closed, tag-complete DMA. Never publish an address,
    // raw timestamp, or data from a held or incomplete mapping.
    uint32_t delta(unsigned tag) const {
        if (stage<8 || !clean || !released || !Batch::ok() || changed!=5 || tags!=0xbc ||
            r.flags!=record::success || !eventValue(3) || !eventValue(2) ||
            eventValue(3)<=eventValue(2)) return 65535;
        const auto d=tag==5 ? int64_t(eventValue(5)>>12)-int64_t(eventValue(3)):
            tag==7 ? int64_t(eventValue(7))-int64_t(eventValue(3)):
            int64_t(eventValue(4))-int64_t(eventValue(3)-eventValue(2));
        return d>=-32768 && d<32767 ? uint32_t(d+32768):65535;
    }
    template<class Backend>
    bool run(Backend &backend,const record::Handoff &h,PXIeTomicTDC bounds,uint64_t prior) {
        if (!r.begin() || !begin() || !c.online || !prior || !h.fromRef || h.fromPair ||
            !h.matches(0,1) || h.records!=1 || h.raw || bounds.minCode<60 ||
            bounds.maxCode>200 || bounds.minCode>=bounds.maxCode) return false;
        cal=bounds;
        previous=prior;
        r.handoff=h;
        r.rearmed=true;
        c.start=c.timer.nowUS();
        link::Test test(c.pci,c.bar,c.timer,backend,bus,this);
        test.run(true);
        if (bus.flags&link::restored) r.flags|=record::restored;
        r.finished=true;
        r.elapsed=uint32_t(c.timer.nowUS()-c.start);
        if (stage!=8 || !clean || !released || !bridge.sealed() || issued==bridge.listener() || r.flags!=record::success ||
            r.error!=Error::none || !r.template slotReady<1>() || r.finalState!=1 ||
            !r.polls || r.polls>128 || !(r.seen&32) || !(r.seen&1024) || (r.seen&~0x468u) ||
            !bus.masterUS || bus.masterUS>=link::limitUS || r.elapsed>=500000 ||
            !latch.valid(bridge.listener(),r.records) || latch.after==3 ||
            countProof!=15 || routeProof!=0x7f || !programmed || !cleared || dividerWrites!=0xfff || dividerAcks!=0xfff ||
            (dividerStatus&0x4444)!=0x4444 || captureStatus!=0xc03 ||
            ackPolls<21 || ackPolls>21*record::maxPolls ||
            r.routeTrace!=15 || r.sources!=4 || r.stoppedMask!=link::all || r.afterMask!=link::all ||
            !c.available() || !Batch::ok() || !deferredBaseline(preArmCount) ||
            !controllerHeld || preArmCredit || baselineChecks!=2 || zeroCreditChecks!=4 ||
            tags!=0xbc || changed!=5 || observed!=40 || left!=8 ||
            !reading.parse(events,changed,cal,previous)) return false;
        stage=9;
        return true;
    }
};
} // namespace topaz::clockPulse
