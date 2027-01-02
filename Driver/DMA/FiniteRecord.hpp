#pragma once
#include "../../Shared/Headers/StreamFlow.h"
#include "../../Shared/Headers/BulkFlow.h"
#include "../../Shared/Headers/RecordRing.h"
#include "DMALink.hpp"
#include "../Tomic/TomicOrigin.hpp"

// One fixed two-record burst. The separate engine-2 transfer only
// collects event words. No external line selection or user register input.
namespace topaz::record {
using dma::pair;
using dma::missing;
enum class Error : uint32_t {
    none, context, command, decode, identity, unsafe, offline, timeout, read, budget,
    mode, serial, idle, memory, layout, decimation, state, count, status, cleanup, restore
};
enum class Stage : uint32_t {
    start, snapshot, prepare, input, timing, memory, arm, observe, stop, cleanup, final
};
enum Flags : uint32_t {
    identified=1, safe=2, inputReady=4, timing=8, memory=16, reset=32, armed=64,
    complete=128, stopped=256, counted=512, idle=1024, normal=2048, modes=4096,
    healthy=8192, restored=16384
};
constexpr uint32_t success=(restored<<1)-1;
constexpr uint32_t points=PXIeRecordPoints, span=PXIeRecordStride, divisor=PXIeRecordDivisor, maxPolls=128;
constexpr uint32_t segments=PXIeRecordSegments;
constexpr uint32_t factor=PXIeRecordTimeFactor;
static_assert(factor==8 && (divisor==1 || divisor==125));
constexpr uint32_t preTicks=(points/2*divisor+factor-1)/factor;
constexpr uint32_t postTicks=preTicks+1+64*divisor/factor;
// NI k3606 with timing[0x110] = 4112 and denominator (10001-10000)*16.
// Test the third interval independently without inferring a duration in seconds.
constexpr uint32_t thirdInterval=257;
constexpr uint32_t bias=PXIeRecordBias;
static_assert(bias<=2 && (!bias || PXIeRecordNormalADC));
constexpr uint32_t biasChannel=bias ? bias-1 : 0;
constexpr uint32_t biasEvidence=bias ? (bias | 12u) : 0;
static_assert(segments==2 && points*2<=span && points%2==0);
constexpr uint32_t targetBytes=64+points*2;
constexpr uint32_t maxWrites=1120, maxReads=2304;

// 5160 BAR0+0x201f8. NI k3570 reads the input-specific low bit
// on a 50-ohm path. Require it clear, retain both high flags and
// require the complete high-impedance word after releasing the load.
constexpr uint32_t inputStatus(unsigned loadMask) {
    return loadMask<=3 ? (0xc03u^loadMask):missing;
}
constexpr bool inputMatches(uint32_t word,unsigned loadMask) {
    return loadMask<=3 && word==inputStatus(loadMask);
}
// Only the service fills this from an accepted transfer. These values
// qualify a stopped counter snapshot, never an address, length or grant.
struct Handoff {
    uint64_t raw=0, records=0;
    bool fromBuffer=false;
    // Only a sealed Live REF predecessor can introduce the pair flag.
    // A partial STOP can have both a count of one and a byte cursor.
    bool fromRef=false,fromPair=false,rollingAfterPartial=false;
    bool active() const {return fromBuffer || raw || fromRef || fromPair || rollingAfterPartial;}
    bool partialPair() const {
        return ((fromRef && fromPair && !fromBuffer && !rollingAfterPartial) ||
                (rollingAfterPartial && fromBuffer && !fromRef && !fromPair)) &&
            records==1 && raw>=64 && !(raw%8) &&
            raw<uint64_t(PXIeLiveRefStrideLimit)*PXIeCrossStride;
    }
    // Programming a fresh segment limit resets the number of complete
    // records independently of the byte cursor. Never accept a different
    // nonzero cursor, even after a wrap or a change of capture mode.
    bool clearedRecord(uint64_t bytes,uint64_t count) const {
        return !count && bytes==raw && partialPair();
    }
    bool matches(uint64_t bytes,uint64_t count) const {
        if (!active() || PXIeStampAPI<PXIeHandoffAPI || (fromPair && !fromRef) ||
            (rollingAfterPartial && !partialPair())) return false;
        if (fromRef) {
            const unsigned total=fromPair ? 2:1;
            if (fromBuffer || records>total || (records==total && raw) ||
                raw>=uint64_t(PXIeLiveRefStrideLimit)*PXIeCrossStride ||
                raw%8 || (raw && raw<64)) return false;
        } else if (fromBuffer) {
            if (records>16 || raw%8 || (raw && raw<64)) return false;
        } else if (records || raw<PXIeBulkWindowBytes || raw%64) return false;
        return (!bytes && !count) || (bytes==raw && count==records) || clearedRecord(bytes,count);
    }
};

struct Result {
    Handoff handoff{};
    bool attempted=false, finished=false, rearmed=false;
    // Pinned only by the passive controller using a sealed last reference.
    // Other users of rearmed must keep their original two-slot rules.
    unsigned resumedInputDepth=0;
    // Only a new four-slot paired step arm can receive this from the
    // service's last completed and archived ticket.
    bool resumedJointSteps=false;
    Error error=Error::none;
    Stage stage=Stage::start, failedAt=Stage::start;
    uint32_t flags=0, reads=0, writes=0, elapsed=0, code=0;
    uint32_t errorAt=0, errorValue=0, lastOffset=0, last=0;
    uint32_t oldControl=missing, oldEvent=missing, event=missing, finalEvent=missing;
    uint32_t before=missing, first=missing, state=missing, finalState=missing, polls=0, seen=0;
    uint32_t memoryStatus=missing, controller=missing, ratio=missing, status=missing;
    uint32_t clockSteps=0;
    uint32_t adc=missing, clock=missing, finalMemory=missing, finalControl=missing;
    uint32_t wave=missing, stamp=missing, stoppedMask=0, afterMask=0;
    // Preserve exactly the six k9946 observations. No polling of a
    // running slot by the host and no host-controlled offsets or sizes.
    struct Snapshot {
        uint32_t before=0, after=0, raw=0, done=0;
    } progress[PXIeProgressCount]{};
    uint32_t observations=0;
    bool progressing() const {
        if (observations!=PXIeProgressCount) return false;
        for (unsigned i=0;i<observations;++i) {
            const auto &p=progress[i];
            if (p.done!=i/PXIeProgressPerSlot || p.raw<64 || p.raw>span ||
                p.before>p.after || p.after>=12000 ||
                (i && p.before<progress[i-1].after) ||
                (i%PXIeProgressPerSlot && (p.raw<=progress[i-1].raw ||
                  p.before-progress[i-1].after<(i<PXIeProgressPerSlot ? 200 : 400)))) return false;
        }
        return true;
    }
    void snapshot(uint64_t *out) const {
        static_assert(PXIeProgressCount==6 && PXIeRecordScalars==16);
        out[0]=observations;
        out[1]=progressing();
        for (unsigned i=0;i<PXIeProgressCount;++i) {
            const auto &p=progress[i];
            out[2+i*2]=pair(p.before,p.after);
            out[3+i*2]=pair(p.raw,p.done);
        }
        out[14]=out[15]=0;
    }
    uint32_t routeTrace=0, biasTrace=0, sources=0, emitted=0, changes=0, history[8]{};
    void observe() {
        if (changes && (history[changes-1]&255)==state) return;
        if (changes<8) history[changes++]=(polls<<8)|state;
    }
    bool pairedReference() const {
        unsigned visits=0;
        for (unsigned i=0;i<changes && i<8;++i) visits+=(history[i]&255)==5;
        return (emitted&12)==12 && visits==2;
    }
    uint32_t pulses() const { return (emitted&1)+((emitted>>1)&1)+((emitted>>2)&1)+((emitted>>3)&1); }
    uint32_t idlePolls=0, readyPolls=0, configPolls=0, mask=0;
    uint64_t initialRaw=UINT64_MAX, initialRecords=UINT64_MAX;
    // Retained by the service after a verified STOP with zero records.
    // This is a byte count. It is never written to the FPGA or used as an address.
    uint32_t quietCursor=0;
    bool quietBaseline() const {
        return rearmed && quietCursor>=64 && quietCursor<2u*PXIeCrossStride && !(quietCursor%8) &&
            !initialRecords && (!initialRaw || initialRaw==quietCursor);
    }
    uint64_t raw=UINT64_MAX, records=UINT64_MAX, afterRaw=UINT64_MAX, afterRecords=UINT64_MAX;
    bool begin() {
        if (attempted) return false;
        attempted=true;
        return true;
    }
    bool fail(Error f) {
        if (error==Error::none) {
            error=f;
            failedAt=stage;
            errorAt=lastOffset;
            errorValue=last;
        }
        return false;
    }
    // k9946 reports a completed-record count and progress in the
    // current record. A closed slot with zero progress is NOT a length
    // measurement. Require fresh counters and the v26 completion state.
    bool baselineOK() const {
        // At most a whole previous set with zero open-slot bytes may
        // survive until ARM. An independent event check proves freshness.
        return initialRecords==0 || (rearmed && initialRecords==segments && initialRaw==0);
    }
    template<unsigned slots>
    bool resumedInputBaseline() const {
        static_assert(slots==1 || slots==2 || slots==4 || slots==8 || slots==16);
        return PXIeStampAPI>=PXIeInputSeriesDepthAPI && slots!=2 && rearmed &&
               resumedInputDepth==slots && !quietCursor && !initialRaw &&
               (!initialRecords || initialRecords==slots);
    }
    template<unsigned slots>
    bool jointBaseline() const {
        return PXIeStampAPI>=PXIeJointRearmAPI && resumedJointSteps && slots==4 && rearmed &&
            !resumedInputDepth && !quietCursor && !initialRaw && (!initialRecords || initialRecords==slots);
    }
    template<unsigned slots>
    bool stepBaseline() const {
        return resumedJointSteps ? jointBaseline<slots>() :
            !rearmed && !resumedInputDepth && !quietCursor && !initialRaw && !initialRecords;
    }
    template<unsigned slots=segments>
    bool slotReady(unsigned loadMask=0) const {
        static_assert(slots==1 || slots==2 || slots==4 || slots==8 || slots==16);
        if (handoff.active())
            return !handoff.fromBuffer && handoff.matches(initialRaw,initialRecords) &&
                !raw && !afterRaw && records==slots && afterRecords==slots &&
                state==10 && inputMatches(status,loadMask);
        if (resumedJointSteps)
            return !loadMask && jointBaseline<slots>() && !raw && !afterRaw && records==slots &&
                afterRecords==slots && state==10 && status==0xc03;
        if (resumedInputDepth)
            return resumedInputBaseline<slots>() && !raw && !afterRaw && records==slots &&
                afterRecords==slots && state==10 && inputMatches(status,loadMask);
        if (quietCursor)
            return quietBaseline() && !raw && !afterRaw && records==slots &&
                afterRecords==slots && state==10 && inputMatches(status,loadMask);
        if constexpr (slots!=2)
            return !rearmed && !initialRaw && !initialRecords && !raw && !afterRaw &&
                records==slots && afterRecords==slots && state==10 && inputMatches(status,loadMask);
        return initialRaw==0 && baselineOK() && records==segments && afterRecords==segments &&
            afterRaw==raw && ((raw==0 && state==10 && inputMatches(status,loadMask)) || (!loadMask && raw==targetBytes));
    }
    bool ok() const {
        return attempted && finished && stage==Stage::final && error==Error::none && !code &&
            flags==success && ratio==divisor && polls && polls<=maxPolls && (state==1 || state==10) && finalState==1 &&
            slotReady() && !(status&0x100) && sources==4 && changes &&
            routeTrace==(PXIeRecordWaitReference ? 15u : 0u) && biasTrace==biasEvidence && readyPolls>=4+PXIeRecordBiasMinReads &&
            writes==49+observations+PXIeRecordRouteWrites+PXIeRecordBiasWrites+2*(polls+pulses()+idlePolls-3) &&
            event==16 && finalEvent==oldEvent && finalControl==oldControl &&
            stoppedMask==dma::link::all && afterMask==stoppedMask &&
            reads<=maxReads && writes<=maxWrites;
    }
    void meta(uint64_t *out) const {
        static_assert(PXIeRecordScalars==16);
        out[0]=pair(uint32_t(error),uint32_t(error==Error::none?stage:failedAt));
        out[1]=pair(flags,ok());
        out[2]=pair(reads,writes);
        out[3]=pair(elapsed,code);
        out[4]=pair(errorAt,errorValue);
        out[5]=pair(before,first);
        out[6]=pair(state,finalState);
        out[7]=pair(polls,seen);
        out[8]=raw; out[9]=records;
        out[10]=afterRaw; out[11]=afterRecords;
        out[12]=pair(status,ratio);
        out[13]=pair(memoryStatus,controller);
        out[14]=pair(stoppedMask,afterMask);
        out[15]=pair(wave,stamp);
    }
    void trace(uint64_t *out) const {
        out[0]=pair(oldControl,finalControl);
        out[1]=pair(oldEvent,event);
        out[2]=pair(finalEvent,finalMemory);
        out[3]=pair(adc,clock);
        out[4]=pair(idlePolls,readyPolls);
        out[5]=pair(configPolls,mask);
        out[6]=pair(points,span);
        out[7]=pair(divisor,targetBytes);
        out[8]=pair(sources|(biasTrace<<8)|(routeTrace<<12),emitted);
        out[9]=pair(changes,pulses());
        for (unsigned i=0;i<4;++i) out[10+i]=pair(history[2*i],history[2*i+1]);
        out[14]=initialRaw;
        out[15]=initialRecords;
    }
};

enum class Layout { standard, shared, ring, circular, multiTurn, bulkTurns };

// Several triggered records per software ARM. The FPGA counts records and
// rearms itself. Record n is written to slot n % slots, so the onboard
// aperture is a circular buffer of whole records. The two memory words do
// not depend on the requested count, exactly as in the NI-SCOPE sequence.
struct SlotRing {
    uint32_t span=0,slots=0,total=0;
    constexpr bool enabled() const {return span || slots || total;}
    constexpr bool valid() const {
        const uint64_t bytes=uint64_t(PXIeRecordRingMiB)<<20;
        return !enabled() || (span>=PXIeRecordStride && !(span%128) &&
            (span==PXIeRecordRingShortSpan || span==PXIeRecordRingLongSpan || pxieRecordLength(span/4-PXIeRecordGuard)) &&
            slots==bytes/span && (slots>=2 || (slots==1 && total==1)) && total && total<=PXIeRecordRingRun);
    }
    // NI k1176. Record n survives until the writer has completed n + slots
    // records. At that count the writer already fills the slot again,
    // unless it was the last requested record.
    constexpr bool retains(uint64_t record,uint64_t completed) const {
        return record<completed && (completed<record+slots || (completed==record+slots && completed==total));
    }
    constexpr uint32_t slot(uint64_t record) const {return uint32_t(record%slots);}
};
// The same 2 GiB as a deep record, with the same two length registers.
static_assert(uint64_t(PXIeRecordRingMiB)<<20==uint64_t(PXIeDeepGroups)*8 && PXIeRecordRingShortSpan==PXIeRecordStride);

template<class PCI,class Timer,bool live=false,bool blocks=false,Layout layout=Layout::standard,unsigned periodNS=1000,
         bool restoreAnalog=false,unsigned slots=segments,bool jointListener=false,bool extendedSteps=false,
         unsigned rollingDivider=0>
struct Capture {
    static_assert(!jointListener || ((slots==2 || slots==4 || slots==8 || slots==16) && layout==Layout::shared && !restoreAnalog));
    static_assert(slots==2 || ((slots==1 || slots==4 || slots==8 || slots==16) && layout==Layout::shared && (restoreAnalog || (slots>=4 && jointListener))));
    static constexpr bool multiTurn=layout==Layout::multiTurn, circular=multiTurn || layout==Layout::circular;
    static constexpr bool turns=layout==Layout::bulkTurns;
    static constexpr bool shared=layout==Layout::shared, ring=layout==Layout::ring || circular || turns;
    // Fractional-ns Live groups are specified solely in 800 ps units.
    // They share the large-window budget with D20. No legacy period
    // can silently request a different decimation factor.
    static constexpr bool fractional=turns && periodNS==0 &&
        (rollingDivider==27 || (rollingDivider>=16 && rollingDivider<=19) || (rollingDivider>=36 && rollingDivider<=38) ||
         (rollingDivider>=8 && rollingDivider<=10) || rollingDivider==12);
    static_assert(fractional || (!rollingDivider && periodNS));
    static constexpr bool largeTurns=turns && (fractional || periodNS==32 || periodNS==24 || periodNS==20 || periodNS==16 || periodNS==12);
    static_assert(!turns || ((largeTurns || periodNS==100 || periodNS==80 || periodNS==64 || periodNS==40) &&
                             live && blocks && slots==2 && !restoreAnalog));
    static_assert(!circular || ((periodNS==1000 || (multiTurn && periodNS==5000)) && slots==2 && !restoreAnalog));
    static_assert(periodNS==1000 || (ring && (largeTurns || periodNS==40 || periodNS==64 || periodNS==80 || periodNS==100 || periodNS==400 || periodNS==600 || periodNS==2000 || periodNS==4000 || periodNS==5000 || periodNS==10000)));
    static_assert(!ring || (live && blocks && PXIeStreamNormalADC && !PXIeStreamBias));
    static_assert(!blocks || live);
    static_assert(!shared || (live && blocks && PXIeStreamNormalADC && !PXIeStreamBias));
    static constexpr uint32_t slotSpan=ring ? unsigned(PXIeRingStride) : shared ? 2u*PXIeCrossStride/slots : blocks ? unsigned(PXIeStreamStride) : span;
    static_assert(!extendedSteps || (shared && restoreAnalog && blocks && live && !jointListener && (slots==8 || slots==16)));
    static constexpr uint32_t maxCaptureUS=(extendedSteps || (jointListener && slots>4)) ?
        PXIeBurstTotalUS+(slots-PXIeBurstCount)*PXIeBurstExtraUS : turns ? (periodNS==12 ? PXIeFastDeadlineUS:(periodNS==16 || fractional) ? PXIeLarge500DeadlineUS:PXIeTurnDeadlineUS)+50000u : multiTurn ? (periodNS==5000 ? PXIeSlowFlowDeadlineUS:PXIeLongFlowDeadlineUS)+50000u : circular ? PXIeFlowDeadlineUS+50000u : ring ? (PXIeRingDeadlineUS/1000u)*periodNS+50000u : blocks ? PXIeStreamDeadlineUS+50000u : 250000u;
    // A disconnected two-input test may need 2 x 40.65 ms for DACs
    // and a final 10 ms selector settle after the controller is idle.
    static constexpr uint32_t cleanupUS=restoreAnalog ? 150000u:100000u;
    static constexpr uint32_t readBudget=multiTurn ? unsigned(PXIeLongFlowMaxReads):circular ? unsigned(PXIeFlowMaxReads):ring ? unsigned(PXIeRingMaxReads) : blocks ? unsigned(PXIeStreamMaxReads) : maxReads;
    static constexpr uint32_t writeBudget=multiTurn ? unsigned(PXIeLongFlowMaxWrites):circular ? unsigned(PXIeFlowMaxWrites):ring ? unsigned(PXIeRingMaxWrites) : blocks ? unsigned(PXIeStreamMaxWrites) : maxWrites;
    static constexpr uint32_t offsetStep=blocks ? unsigned(PXIeStreamBias) : live ? 0 : bias;
    static constexpr uint32_t offsetInput=offsetStep ? offsetStep-1 : 0;
    static_assert(offsetStep<=2 && (!blocks || !offsetStep || PXIeStreamNormalADC));
    static constexpr uint32_t rate=shared ? PXIeCrossDivisor : blocks ? (fractional ? rollingDivider:periodNS*5u/4u) : live ? PXIeLiveDivisor : divisor;
    static constexpr bool usePattern=blocks ? !PXIeStreamNormalADC : live ? !PXIeLiveNormalADC : !PXIeRecordNormalADC;
    // The wait states must remain observable on both cards. Set the long
    // full-rate record lengths separately from the cropped transfer length.
    static constexpr uint32_t pre=shared ? PXIeCrossPreTicks : (points/2*rate+factor-1)/factor;
    static constexpr uint32_t post=shared ? PXIeCrossPostTicks : pre+1+64*rate/factor;
    static constexpr bool routeReference=live || PXIeRecordWaitReference;
    static_assert(!shared || (rate==1 && slotSpan*slots==536870912 && segments==2 &&
                  pre==1280000/8 && post==1359936/8+9 && (pre+post)*64<slotSpan));
    static_assert(!live || shared || (blocks ? ((fractional || rate*4==5*periodNS) && pre==128*rate && post==136*rate+1) :
                                           (rate==250 && pre==32000 && post==34001)));
    PCI *pci;
    uint8_t bar;
    Timer &timer;
    Result &r;
    uint32_t *online;
    uint64_t start=0;
    bool lost=false, cleaning=false, touched=false, serialTouched=false, pending=false, stopping=false;
    uint64_t cleanupStart=0;
    bool timed=false;
    // Rolling and divided hardware references share dual-input timing. Keep
    // the NI two-input timing bit independent of the nominal divider.
    bool clockPair=false;
    // Set once, before setup, by the multi-record controller only.
    SlotRing board{};
    uint32_t selectedRate=rate;
    uint32_t rollingInput=0;
    uint32_t rateWord() const {
        if (rollingInput) return 0x01000000u|(2*selectedRate);
        return selectedRate|(clockPair ? 0x02000000u:0u);
    }
    uint64_t transferStart=0;
    // Credit only the time actually observed during a bounded, master-off
    // Live REF hardware wait. This never extends cleanup or DMA time.
    uint32_t liveWaitUS=0;
    // Raised only for a divided deep record, to its own wait and tail.
    uint32_t liveWaitLimitUS=PXIeLiveRefHoldUS+20000u;
    // Only D15 credits the measured, synchronous setup, once before ARM.
    // The independent clock in Run::timely still starts at the arm command.
    uint32_t frontSetupUS=0;
    bool accountSetup(uint32_t us) {
        static_assert(turns && periodNS==12);
        const uint64_t now=timer.nowUS();
        if (!us || us>=160000 || frontSetupUS || cleaning || now<start || now-start<us ||
            now-start>=maxCaptureUS) return r.fail(Error::timeout);
        frontSetupUS=us;
        return true;
    }

    bool available() {
        if (lost || !__atomic_load_n(online,__ATOMIC_ACQUIRE)) return r.fail(Error::offline);
        if (timed && !cleaning && timer.nowUS()-transferStart>=12000) return r.fail(Error::timeout);
        uint32_t budget=cleaning ? cleanupUS:maxCaptureUS;
        if constexpr (shared && restoreAnalog && slots<=2 && !jointListener) {
            if (!cleaning && liveWaitUS<=liveWaitLimitUS) budget+=liveWaitUS;
        }
        if constexpr (turns && periodNS==12) {
            if (!cleaning) budget+=frontSetupUS;
        }
        return timer.nowUS()-(cleaning?cleanupStart:start)<budget || r.fail(Error::timeout);
    }
    bool get(uint32_t offset,uint32_t &v) {
        if (!available()) return false;
        if (r.reads>=readBudget) return r.fail(Error::budget);
        v=missing;
        pci->MemoryRead32(bar,offset,&v);
        r.lastOffset=offset;
        r.last=v;
        ++r.reads;
        if (v==missing) { lost=true; return r.fail(Error::read); }
        return available();
    }
    bool put(uint32_t offset,uint32_t v) {
        if (!available()) return false;
        if (r.writes>=writeBudget) return r.fail(Error::budget);
        pci->MemoryWrite32(bar,offset,v);
        r.lastOffset=offset;
        r.last=v;
        ++r.writes;
        return true;
    }
    bool waitFor(uint32_t offset,uint32_t mask,uint32_t value,uint32_t &read,
                 uint32_t &polls,Error fault,bool twice=false) {
        const uint64_t t=timer.nowUS();
        for (unsigned i=0;i<maxPolls && timer.nowUS()-t<20000;++i) {
            ++polls;
            if (!get(offset,read)) return false;
            if ((read&mask)==value) {
                if (twice && (!get(offset,read) || (read&mask)!=value)) return r.fail(fault);
                return timer.nowUS()-t<20000 || r.fail(fault);
            }
            timer.pause();
        }
        return r.fail(fault);
    }
    bool preflight() {
        r.stage=Stage::snapshot;
        dma::Report s{};
        if (dma::snapshot(pci,bar,timer,start,s,online)!=dma::Error::none) {
            r.lastOffset=s.lastOffset; r.last=s.last; r.reads=s.reads;
            // Let compound captures suppress subsequent BAR cleanup
            // even if the missing read occurred inside the DMA snapshot.
            if (s.error==dma::Error::disconnected) lost=true;
            return r.fail(Error::identity);
        }
        r.reads=s.reads;
        r.flags|=identified;
        r.stoppedMask=s.stopped;
        if (!dma::link::idle(s,live || r.rearmed) || s.active || s.stopped!=dma::link::all) return r.fail(Error::unsafe);
        r.stage=Stage::prepare;
        uint32_t fifo;
        if (!get(0x20184,r.oldControl) || (r.oldControl&~4u) ||
            !get(0x2024c,r.oldEvent) || (r.oldEvent&~2u) ||
            !get(0x20168,fifo) || fifo!=0x60202004) return r.fail(Error::mode);
        r.flags|=safe;
        return true;
    }
    bool adcPattern(bool on) {
        uint32_t value=0;
        auto ready=[&]() { return waitFor(0x20e58,1,1,value,r.readyPolls,Error::serial); };
        if (!ready() || !put(0x20e5c,(on?0x811180:0x810180)|dma::converterMode(timer,0)) || !put(0x20e54,0x02021710)) return false;
        serialTouched=true;
        if (!ready()) return false;
        const uint64_t t=timer.nowUS();
        timer.delayUS(500);
        return (timer.nowUS()-t>=500 && available()) || r.fail(Error::timeout);
    }
    // The three serial frames and settling interval are the ones tested
    // by v14. Neither the channel nor the code comes from a caller.
    bool biasStep(bool restoreOffset) {
        if constexpr (!offsetStep) return true;
        if (timed || restoreOffset!=cleaning || (restoreOffset ? !r.biasTrace : r.biasTrace!=0))
            return r.fail(Error::context);
        uint32_t value=0;
        auto ready=[&]() { return waitFor(0x20e58,1,1,value,r.readyPolls,Error::serial); };
        if (!ready()) return false;
        // Once the first command can reach the serial port, attempt the
        // midpoint on cleanup even if later ready checks time out.
        r.biasTrace|=offsetStep;
        const uint32_t code=restoreOffset ? 0x8000 : 0x8200;
        if (!put(0x20e5c,0x180000+(offsetInput<<16)+code) || !put(0x20e54,0x065a1701) ||
            !ready() || !ready() || !put(0x20e60,4) || !put(0x20e5c,0x111fd6dd) ||
            !put(0x20e54,0x0f422410+(offsetInput<<18)) || !ready() || !ready() ||
            !put(0x20e5c,0) || !put(0x20e54,0x025e0701) || !ready()) return false;
        const auto t=timer.nowUS();
        timer.delayUS(30000);
        if (!available() || timer.nowUS()-t<30000) return r.fail(Error::timeout);
        r.biasTrace|=restoreOffset ? 8 : 4;
        return true;
    }
    bool stop(uint32_t &state,bool firstStop) {
        if (stopping) return false;
        stopping=true;
        // k9944 calls k9943 on each iteration. Release bit 5 after
        // EVERY read or a transition away from the old state stays hidden.
        if (firstStop && !put(0x20184,4)) return false;
        const uint64_t t=timer.nowUS();
        for (unsigned i=0;i<maxPolls && timer.nowUS()-t<20000;++i) {
            ++r.idlePolls;
            if (!put(0x20184,0x24) || !get(0x201a0,state) || !put(0x20184,4)) return false;
            if (state==1) {
                pending=stopping=false;
                return true;
            }
            timer.pause();
        }
        return r.fail(Error::idle);
    }
    // k2286 configures in private order. Public start/arm/reference/advance
    // IDs map through DMF, MAPI and libnihsdru to 2/1/3/0. No advance
    // pulse and no writes to PXI/PFI outputs.
    static constexpr uint32_t inputs[4]={0x20a5c,0x20a54,0x20a50,0x20a58};
    static constexpr unsigned startInput=2, armInput=1, referenceInput=3;
    bool measureSlot(unsigned slot) {
        static_assert(PXIeProgressPerSlot==3);
        if (slot>=segments || r.observations!=slot*PXIeProgressPerSlot) return r.fail(Error::state);
        const uint32_t interval=slot ? 400 : 200;
        for (unsigned j=0;j<PXIeProgressPerSlot;++j) {
            if (j) timer.delayUS(interval);
            if (!available()) return false;
            const auto a=timer.nowUS()-transferStart;
            uint64_t raw=0,done=0;
            if (!counts(raw,done)) return false;
            const auto b=timer.nowUS()-transferStart;
            auto &s=r.progress[r.observations++];
            s={uint32_t(a),uint32_t(b),raw>UINT32_MAX?UINT32_MAX:uint32_t(raw),
               done>UINT32_MAX?UINT32_MAX:uint32_t(done)};
            if (a>b || b>=12000 || (j && a<r.progress[r.observations-2].after+interval))
                return r.fail(Error::timeout);
            if (done!=slot || raw<64 || raw>span ||
                (j && raw<=r.progress[r.observations-2].raw)) return r.fail(Error::count);
        }
        return true;
    }
    bool trigger() {
        // k7674(3), router path with k2284 input[3] = [0,0,0,3,0]. The timing
        // latch has already been released. A level that persists for
        // multiple polls is one visit, never a second trigger.
        if constexpr (routeReference) {
            if (r.state==5) {
                if (!r.changes || r.history[r.changes-1]!=((r.polls<<8)|5)) return true;
                if (r.emitted&8) return r.fail(Error::state);
                if (timed && !measureSlot((r.emitted&4)?1:0)) return false;
                if (!put(inputs[referenceInput],0x14000)) return false;
                r.emitted|=(r.emitted&4) ? 8u : 4u;
                return put(inputs[referenceInput],0x18000);
            }
            if (r.emitted&4) return true;
        }
        const unsigned i=r.state==2?0:r.state==4?1:r.state==5?2:3;
        if (i==3 || (r.emitted&(1u<<i))) return true;
        if (i==0 && r.emitted) return r.fail(Error::state);
        if (i==1 && (r.emitted&4)) return r.fail(Error::state);
        const unsigned input=i==0?startInput:i==1?armInput:referenceInput;
        if (!put(inputs[input],0x8000)) return false;
        r.emitted|=1u<<i;
        return put(inputs[input],0x4000);
    }
    // Program the slot size and the aperture, then commit both. Runs only
    // with an idle controller. A multi-record rearm repeats this section.
    bool layoutMemory(uint32_t bytes,uint32_t aperture) {
        if (!put(0x21038,0) || !put(0x21014,bytes) || !put(0x21010,aperture) || !put(0x2102c,1) ||
            !waitFor(0x2102c,1,0,r.controller,r.configPolls,Error::layout,true)) return false;
        // k7650 -> k10166, zero P2P mode only. Both reset strobes precede
        // the existing disable write. This runs with bus mastering off.
        return put(0x31054,1) && put(0x31000,1) && put(0x2104c,0x40000000);
    }
    template<bool clockPulse=false>
    bool setup(bool edgeInput=false,Origin origin={},Holdoff holdoff={},unsigned window=0,LiveDepth liveDepth={}) {
        if constexpr (clockPulse) {
            static_assert(shared && restoreAnalog && !jointListener && slots==1 && rate==1);
            if (!edgeInput || origin.code || window || holdoff.code || liveDepth.enabled() ||
                !r.handoff.fromRef || r.handoff.fromPair || !r.rearmed) return r.fail(Error::context);
        }
        const bool boardPair=board.enabled() && board.total==2 && board.slots>=2 && liveDepth.enabled();
        if (!liveDepth.valid() || (liveDepth.resident && (!board.enabled() || window!=2)) || (liveDepth.enabled() && (!liveDepth.supports(slots) ||
            (slots==2 && window!=2) || !shared || !edgeInput ||
            !restoreAnalog || jointListener || origin.code || (holdoff.code && slots!=2 && !boardPair) || window==1)))
            return r.fail(Error::context);
        if (!board.valid() || (board.enabled() && (slots!=1 || !shared || !restoreAnalog || jointListener ||
            !edgeInput || window!=2 || !liveDepth.enabled() || origin.code || (holdoff.code && !boardPair) ||
            board.span!=PXIeRecordRingSpan((liveDepth.resident ? liveDepth.residentGroups:liveDepth.groups())*2))))
            return r.fail(Error::context);
        if (!holdoff.valid(boardPair ? 2:slots,window) || ((window || holdoff.code) && (!shared || !edgeInput || !restoreAnalog || jointListener)))
            return r.fail(Error::context);
        if (!origin.valid() || (origin.code && (!shared || !edgeInput || (!restoreAnalog && !(jointListener && origin.joint())))))
            return r.fail(Error::context);
        if (edgeInput && !blocks) return r.fail(Error::context);
        if constexpr (turns && rate<15) {
            if (!rollingInput) return r.fail(Error::context);
        }
        if (rollingInput && (rollingInput>2 || !clockPair || !blocks || liveDepth.enabled() || board.enabled()))
            return r.fail(Error::context);
        if (clockPair && (!ring || circular || edgeInput || r.clockSteps ||
            !(largeTurns || periodNS==40 || periodNS==64 || periodNS==80 || periodNS==100 || periodNS==400 || periodNS==2000 || periodNS==4000 || periodNS==10000)))
            return r.fail(Error::context);
        // Without the pair bit a multiple-of-four divider can retain
        // four samples from input 0 and none from input 1.
        if (liveDepth.divider>1) {
            if (!liveDepth.enabled() || clockPair || r.clockSteps) return r.fail(Error::context);
            clockPair=true;
        }
        r.stage=Stage::input;
        // Reassert the same ADC data mode used after alignment, with
        // the bus master off. Use the same bounded ready/settle sequence.
        if (!adcPattern(usePattern) || !biasStep(false)) return false;
        r.flags|=inputReady;
        r.stage=Stage::timing;
        // k7651, k1229/k3610. Leave peer-to-peer disabled. Retain the
        // current clock and analog paths, use no calibration coefficients.
        touched=true;
        if (!put(0x2104c,0x40000000) || !put(0x20780,0x13) ||
            !put(0x20184,0) || !put(0x2024c,16) || !get(0x2024c,r.event) ||
            r.event!=16) return r.fail(Error::mode);
        if (!stop(r.before,true)) return false;
        if (clockPair) {
            if (!put(0x20134,0xe801e848u)) return false;
            r.clockSteps|=1;
        }
        selectedRate=liveDepth.enabled()?liveDepth.divider:rate;
        if (!put(0x20424,rollingInput==2 ? 1:0) || !put(0x20420,0x30000000|rateWord())) return false;
        if (clockPair) r.clockSteps|=2;
        // The isolated k803 timing probe transfers no waveform.
        // Both counts are 64-bit register pairs in base clock ticks. Only
        // the deepest records at the slowest rates use the upper words.
        const uint64_t lead=clockPulse ? 1u:liveDepth.enabled()?liveDepth.lead():(origin.code ? origin.lead():pre);
        const uint64_t trail=rollingInput ? pre+1+64*rate/16 :
            clockPulse ? 66u:liveDepth.enabled()?liveDepth.trail():(origin.code ? origin.trail():post);
        if (!put(0x2042c,1) || !put(0x20290,uint32_t(lead)) || !put(0x20294,uint32_t(lead>>32)) ||
            !put(0x20298,uint32_t(trail)) || !put(0x2029c,uint32_t(trail>>32)) ||
            !put(0x201cc,holdoff.ticks()) || !put(0x201c8,0) || !put(0x201d0,thirdInterval)) return false;
        // k7698 with settings + 0x3c0 = 0. Select the same Tomic source
        // command used in startup, before BME, so k2285 takes the router path.
        if constexpr (routeReference) {
            if (!put(0x20e0c,0x200020)) return false;
            r.routeTrace|=1;
        }
        for (auto address:inputs) {
            const uint32_t input=(routeReference && address==inputs[referenceInput]) ? (edgeInput ? 0x10000 : 0x18000) : 0x4000;
            if (!put(address,input)) return false;
            if (input==0x18000 || input==0x10000) r.routeTrace|=2;
            ++r.sources;
        }
        r.flags|=timing;
        r.stage=Stage::memory;
        uint32_t sync=0;
        if (!put(0x21088,1) || !get(0x2000c,sync) || !put(0x21088,2) || !get(0x2000c,sync) ||
            !waitFor(0x21030,1,1,r.memoryStatus,r.configPolls,Error::memory,true) ||
            !waitFor(0x21030,2,2,r.memoryStatus,r.configPolls,Error::memory,true) ||
            r.memoryStatus!=0xd3) return r.fail(Error::memory);
        const uint32_t bytes=board.enabled() ? board.span:slotSpan;
        if (!layoutMemory(bytes,board.enabled() ? board.slots*board.span:slots*bytes)) return false;
        r.flags|=memory;
        return true;
    }
    bool counts(uint64_t &raw,uint64_t &records) {
        uint32_t a,b,c,d;
        if (!put(0x21098,1) || !get(0x2109c,a) || !get(0x210a0,b) ||
            !get(0x210a4,c) || !get(0x210a8,d)) return false;
        raw=pair(a,b);
        records=pair(c,d);
        return true;
    }
    // A state latch is older than the count latch. Only a snapshot
    // following the idle acknowledgement may seed a subsequent ARM.
    bool stopAndCount(uint32_t &state,uint32_t &status,uint64_t &raw,uint64_t &records,
                      bool final=false) {
        if (!pending || !stop(state,false)) return false;
        // Even a subsequent read fault must not make cleanup repeat
        // STOP. Intermediate Multi-Record runs still rearm in place.
        if (final) r.flags|=stopped;
        return get(0x201f8,status) && counts(raw,records);
    }
    bool stopAndCount() {
        return stopAndCount(r.finalState,r.status,r.afterRaw,r.afterRecords,true);
    }
    bool prepare(bool edgeInput=false) {
        if (!preflight() || !setup(edgeInput)) return false;
        r.stage=Stage::arm;
        uint32_t state;
        return stop(state,true);
    }
    bool once() { return prepare() && acquire(); }
    // A live stop comes only from the service's verified 64-bit latch.
    // It is compared once and never reused as a seek, grant or clock.
    bool arm(uint32_t previous=0,uint32_t priorTurn=0,uint64_t rollingStop=0) {
        if (rollingStop && (!ring || !blocks || !clockPair || !r.rearmed ||
            previous || priorTurn || rollingStop%64 || rollingStop<PXIeBulkWindowBytes ||
            r.resumedInputDepth || r.resumedJointSteps || r.quietCursor))
            return r.fail(Error::context);
        if (priorTurn) {
            if (!turns || !r.rearmed || !PXIeTurnTerminal(priorTurn,previous)) return r.fail(Error::context);
        } else if (previous && (!live || previous>=slotSpan)) return r.fail(Error::context);
        if (r.resumedJointSteps && (!shared || !live || !blocks || slots!=4 || extendedSteps ||
            previous || !r.rearmed || r.resumedInputDepth || r.quietCursor || jointListener==restoreAnalog ||
            PXIeStampAPI<PXIeJointRearmAPI)) return r.fail(Error::context);
        if (r.quietCursor && (!shared || previous || !r.rearmed)) return r.fail(Error::context);
        if (r.resumedInputDepth && (!shared || !restoreAnalog || jointListener || extendedSteps ||
            previous || !r.rearmed || r.quietCursor || slots==2 || r.resumedInputDepth!=slots))
            return r.fail(Error::context);
        if (clockPair && r.clockSteps!=3) return r.fail(Error::context);
        if (!put(0x20420,0x08000000|rateWord())) return false;
        if (clockPair) r.clockSteps|=4;
        if (!waitFor(0x20420,1u<<27,0,r.ratio,r.configPolls,Error::decimation,true)) return false;
        if (r.ratio!=rateWord()) return r.fail(Error::decimation);
        if (clockPair) r.clockSteps|=8;
        if (!put(0x21098,16) || !put(0x202a0,board.enabled() ? board.total:slots) || !put(0x202a4,0)) return false;
        // A sealed input set may retain its complete count and zero
        // open bytes. A previous streaming stop must
        // have zero records and either its own byte cursor or zero.
        if (!counts(r.initialRaw,r.initialRecords)) return false;
        if (r.handoff.active()) {
            if ((r.handoff.fromRef && slots>2) ||
                previous || priorTurn || r.resumedInputDepth || r.resumedJointSteps || r.quietCursor ||
                (r.handoff.fromBuffer ? !(ring && blocks && clockPair) :
                    (!shared || !restoreAnalog || jointListener || extendedSteps || rollingStop)) ||
                !r.handoff.matches(r.initialRaw,r.initialRecords)) return r.fail(Error::count);
        } else if (rollingStop) {
            if (r.initialRecords || (r.initialRaw && r.initialRaw!=rollingStop))
                return r.fail(Error::count);
        } else if (r.resumedJointSteps) {
            if (!r.template jointBaseline<slots>()) return r.fail(Error::count);
        } else if (r.quietCursor) {
            if (!r.quietBaseline()) return r.fail(Error::count);
        } else if (r.resumedInputDepth) {
            if (!r.template resumedInputBaseline<slots>()) return r.fail(Error::count);
        } else if (!r.baselineOK() || (slots!=2 && (r.rearmed || r.initialRaw || r.initialRecords)) ||
                   (ring && previous && r.initialRecords) ||
                   (r.initialRaw && (!previous || r.initialRaw!=previous))) return r.fail(Error::count);
        r.flags|=reset;
        pending=true;
        if (!put(0x20184,1) || !put(0x20184,8)) return false;
        r.flags|=armed;
        r.stage=Stage::observe;
        return true;
    }
    // A completed state and the command that returns the controller to
    // idle are distinct operations. Some event sources may reset on STOP.
    bool observeComplete() {
        static_assert(!live);
        if (!arm()) return false;
        const uint64_t t=timer.nowUS();
        for (;r.polls<maxPolls && timer.nowUS()-t<20000;) {
            ++r.polls;
            if (!put(0x20184,0x28) || !get(0x201a0,r.state)) return false;
            if (r.polls==1) r.first=r.state;
            if (!r.state || r.state>16) return r.fail(Error::state);
            r.observe();
            r.seen|=1u<<r.state;
            if (r.state==1 || r.state==10) {
                r.flags|=complete;
                break;
            }
            if (!put(0x20184,8)) return false;
            if (r.polls==maxPolls) break;
            if (!trigger()) return false;
            timer.pause();
        }
        // k9946 latches both pairs, including a 64-byte offset. Preserve
        // them even on a clean timeout. No synthetic edge or second arm.
        if (timed && (r.flags&complete)) {
            // Allow pending memory and timestamp writes to finish before
            // latching the final counters. No new ARM or software trigger.
            const auto settle=timer.nowUS();
            timer.delayUS(500);
            if (!available() || timer.nowUS()-settle<500) return r.fail(Error::timeout);
        }
        if (!counts(r.raw,r.records)) return false;
        if (!(r.flags&complete) || timer.nowUS()-t>=20000) return r.fail(Error::timeout);
        return true;
    }
    bool finishCapture(unsigned loadMask=0) {
        if (!pending || !(r.flags&complete) || (r.flags&stopped)) return r.fail(Error::context);
        r.stage=Stage::stop;
        if (!stopAndCount()) return false;
        if (r.status&0x100) return r.fail(Error::status); // k9953
        if (!r.slotReady<slots>(loadMask)) {
            // v32 had a stable one-record prefix. Finish the *existing*
            // event transaction for diagnostics when safely stopped,
            // without certifying two records or allowing waveform reads.
            if (!loadMask && slots==2 && timed && r.state==10 && r.finalState==1 && r.status==0xc03 &&
                r.records==1 && r.afterRecords==1 && r.raw==64 && r.afterRaw==64)
                return true;
            return r.fail(Error::count);
        }
        r.flags|=counted;
        return true;
    }
    bool acquire() { return observeComplete() && finishCapture(); }
    bool health() {
        if (!get(0x20100,r.adc) || r.adc!=0x8e0 || !get(0x20e08,r.clock) || r.clock!=0x80000440 ||
            !get(0x21030,r.finalMemory) || (r.finalMemory!=0xd3 && !(live && r.finalMemory==0x13)) ||
            !get(0x24800,r.wave) || ((live || r.rearmed) ? !dma::link::stampIdle(r.wave) : r.wave!=dma::link::waveOff) ||
            !get(0x26800,r.stamp) || !dma::link::stampIdle(r.stamp)) return false;
        for (unsigned i=0;i<16;++i) {
            if (!get(0x2058+i*256,r.mask) || (r.mask&3)!=2) return false;
            r.afterMask|=1u<<i;
        }
        return true;
    }
    void cleanup() {cleanup([](bool){return true;});}
    // A front-panel reference export must be disabled after STOP and
    // before the receiver selector is replaced by the idle command.
    template<class DropExport> void cleanup(DropExport dropExport) {
        cleaning=true;
        cleanupStart=timer.nowUS();
        r.stage=Stage::cleanup;
        if (touched) {
            // A stop command is cleanup, never repeat a failed arm.
            if ((r.flags&stopped) || stop(r.finalState,!pending)) r.flags|=idle;
            else r.fail(Error::cleanup);
        }
        if (!lost && !dropExport(bool(r.flags&idle))) r.fail(Error::cleanup);
        if ((r.flags&idle) && r.routeTrace) {
            // Only the driver-owned startup setting and the former immediate
            // selector are reissued. These writes are commands, not readback.
            if (r.routeTrace&2) {
                if (put(inputs[referenceInput],0x4000)) r.routeTrace|=4;
                else r.fail(Error::cleanup);
            }
            if (put(0x20e0c,0x20002e)) r.routeTrace|=8;
            else r.fail(Error::cleanup);
        }
        if (r.biasTrace && !biasStep(true)) r.fail(Error::cleanup);
        if (serialTouched) {
            if (adcPattern(false)) r.flags|=normal;
            else r.fail(Error::cleanup);
        }
        if (touched && (r.flags&idle)) {
            if (put(0x2024c,r.oldEvent) && get(0x2024c,r.finalEvent) && r.finalEvent==r.oldEvent &&
                put(0x20184,r.oldControl) && get(0x20184,r.finalControl) && r.finalControl==r.oldControl)
                r.flags|=modes;
            else r.fail(Error::cleanup);
        }
        if (clockPair && (r.clockSteps&1)) {
            // Restore only the known aligned setting, never restart a
            // stopped controller. These are issued words, not a readback.
            if ((r.flags&idle) && !lost && (rollingInput!=2 || put(0x20424,0)) &&
                put(0x20134,0x6801e848u)) r.clockSteps|=16;
            else r.fail(Error::cleanup);
        }
        if (touched || serialTouched) {
            if (health()) r.flags|=healthy;
            else r.fail(Error::cleanup);
        }
    }
    void run(bool valid) {
        if (!r.attempted || r.finished) return;
        r.finished=true;
        if (!valid || !online) { r.fail(Error::context); return; }
        start=timer.nowUS();
        if (!available()) return;
        uint16_t cmd=0xffff;
        pci->ConfigurationRead16(4,&cmd);
        if (cmd!=0) { r.fail(Error::command); return; }
        pci->ConfigurationWrite16(4,2);
        cmd=0xffff;
        pci->ConfigurationRead16(4,&cmd);
        if (cmd==2) {
            if (!once() && r.error==Error::none) r.fail(Error::context);
            cleanup();
        } else r.fail(Error::decode);
        pci->ConfigurationWrite16(4,0);
        cmd=0xffff;
        pci->ConfigurationRead16(4,&cmd);
        if (cmd==0) r.flags|=restored;
        else r.fail(Error::restore);
        r.stage=Stage::final;
        const auto delta=timer.nowUS()-start;
        r.elapsed=delta>UINT32_MAX ? UINT32_MAX : uint32_t(delta);
        if (r.error==Error::none && !r.ok()) r.fail(Error::context);
    }
};
} // namespace topaz::record
