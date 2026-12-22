#pragma once
#include "LiveStream.hpp"
#include <new>
#include "../../Shared/Headers/PreviewFeed.h"
#include "../../Shared/Headers/StreamRing.h"
#include "../Tomic/TomicStreamFront.hpp"
#include "../Trigger/PairedStart.hpp"

namespace topaz::stream {
// One selected channel group in the first board slot. A new, finite input
// mapping for each window keeps bus mastering off while awaiting the writer.
constexpr unsigned count=PXIeStreamBlocks, step=PXIeStreamBlockBytes, overlap=PXIeStreamOverlap;
constexpr unsigned margin=PXIeStreamGuard, deadline=PXIeStreamDeadlineUS;
constexpr unsigned span=PXIeStreamStride;
constexpr unsigned target(unsigned index) { return 64+index*step+PXIeStreamWindowBytes+margin; }
static_assert(PXIeStreamLast<PXIeStreamSelectorStride);
static_assert(count==264 && step==30720 && overlap==256 && target(count-1)<span-margin);
static_assert(PXIeStreamDivisor==1250 && PXIeStreamWindowBytes==step+overlap && count+2<=PXIeStreamMaxPolls);
static_assert((count-1)*step/128<=UINT16_MAX && span==16777216 && deadline*8u<span-margin);
static_assert(PXIeStreamPageBytes%128==0 && PXIeStreamPageBytes<4096 &&
              PXIeStreamLast<PXIeStreamPageFirst && PXIeStreamPageFirst+PXIeStreamPageCount<=PXIeStreamSelectorStride);

struct Selector {
    unsigned index=0, method=0;
    bool page() const { return method>=PXIeStreamPageFirst && method<PXIeStreamPageFirst+PXIeStreamPageCount; }
    unsigned offset() const { return page() ? (method-PXIeStreamPageFirst)*PXIeStreamPageBytes : 0; }
    unsigned bytes() const {
        if (!page()) return 0;
        const unsigned left=PXIeStreamWindowBytes-offset();
        return left<PXIeStreamPageBytes ? left : unsigned(PXIeStreamPageBytes);
    }
    bool decode(uint64_t value) {
        if (value>=PXIeStreamRun && value<=PXIeStreamQuery) {
            method=unsigned(value);
            return true;
        }
        if (value<PXIeStreamFirst || value>=PXIeStreamFirst+count*PXIeStreamSelectorStride) return false;
        const unsigned local=unsigned(value-PXIeStreamFirst);
        method=local%PXIeStreamSelectorStride;
        index=local/PXIeStreamSelectorStride;
        return page() || method==PXIeStreamProgress || method==PXIeWaveQuery || method==PXIeWaveDetails ||
               (method>=PXIeWaveFirst && method<=PXIeStreamLast);
    }
};

struct Point {
    uint32_t before=0, after=0, raw=0, done=0, state=0, status=0;
    bool valid(unsigned extent=span,unsigned limit=deadline) const {
        return state==5 && !(status&0x100) && !done && raw>=64 && raw<extent-margin &&
            before<=after && after<limit;
    }
    bool later(const Point &p,unsigned extent=span,unsigned limit=deadline) const {
        return valid(extent,limit) && p.after<=before && raw>p.raw;
    }
    void report(uint64_t *v) const {
        v[0]=dma::pair(before,after);
        v[1]=dma::pair(raw,done);
        v[2]=dma::pair(state,status);
    }
};

// Published only for a rejected acquisition. A window is never exposed
// after its index has advanced or before its transfer has actually begun.
enum class Step : uint32_t {
    entry,prepare,arm,first,credit,pace,cursor,begin,transfer,decode,
    duration,mode,data,seam,order,publish,finalCursor,release,summary
};
enum class BlockIssue : uint32_t {
    none,geometry,seek,link,master,route,count,extent,gate,controller,polls,
    transport,alignment,constant,pattern
};

template<class Wave>
struct Transfer {
    Wave wave;
    uint32_t begin=0, end=0;
    uint32_t expectedSeek(unsigned index) const {
        if (!wave.circular) return index*Wave::blockBytes;
        return Wave::bulkWindow ? PXIeSweepAt(index,Wave::largeWindow).seek:PXIeFlowSeek(index);
    }
    bool dataOK(unsigned index,bool prior) const {
        return wave.activeWindow && wave.slot==0 && wave.streamBlock==index &&
               wave.seek==expectedSeek(index) && wave.resuming==(index!=0 || prior) && wave.validSeek() &&
               (PXIeStreamNormalADC ? wave.normalValid() : wave.patternValid());
    }
    // Interpret the existing result after cleanup, without reading a
    // register, exporting samples, or following a DMA mapping.
    BlockIssue issue(unsigned index,bool prior) const {
        const auto &w=wave;
        if (!w.activeWindow || w.slot || w.streamBlock!=index || w.resuming!=(index!=0 || prior))
            return BlockIssue::geometry;
        if (w.seek!=expectedSeek(index) || !w.validSeek()) return BlockIssue::seek;
        if (!w.bus.wide || !w.bus.closed(true)) return BlockIssue::link;
        if (w.bus.masterUS>=dma::link::limitUS) return BlockIssue::master;
        if (!w.route.verified()) return BlockIssue::route;
        if (!w.countOK(w.bus.count) || w.changed!=Wave::words) return BlockIssue::count;
        if (w.sizeOld!=w.sizeFinal || w.before || w.grantedBytes!=Wave::limit || w.finalCredit)
            return BlockIssue::extent;
        if (w.initialGate!=dma::link::ioMaster || w.finalGate!=w.initialGate) return BlockIssue::gate;
        if (!w.seekReady(w.firstSeek) || !w.seekReady(w.controller) || !w.ready(w.finalController))
            return BlockIssue::controller;
        if (!w.seekProof() || !w.polls || !w.resetPolls || !w.primePolls) return BlockIssue::polls;
        if (!w.ok()) return BlockIssue::transport;
        if (PXIeStreamNormalADC) {
            const auto codes=dma::payload::classify(w.payload);
            if (codes==dma::payload::Codes::misaligned) return BlockIssue::alignment;
            if (codes==dma::payload::Codes::constant) return BlockIssue::constant;
            if (w.patternValid()) return BlockIssue::pattern;
        } else if (!w.patternValid()) return BlockIssue::pattern;
        return BlockIssue::none;
    }
    bool follows(const Transfer &prev) const {
        if (wave.circular!=prev.wave.circular || wave.multiTurn!=prev.wave.multiTurn) return false;
        const unsigned index=wave.streamBlock;
        const unsigned max=Wave::bulkWindow ? Wave::maxTurns:wave.multiTurn ? PXIeLongFlowLimit:PXIeFlowLimit;
        if (wave.circular && (!index || index>=max || prev.wave.streamBlock!=index-1)) return false;
        const unsigned bytes=!wave.circular ? overlap : Wave::bulkWindow ?
            PXIeSweepAt(index,Wave::largeWindow).overlap:PXIeFlowOverlap(index);
        if (!bytes) return wave.circular && (Wave::bulkWindow ? PXIeSweepAt(index,Wave::largeWindow).part:PXIeFlowPart(index))==2 &&
            prev.wave.seek==PXIeRingStride-Wave::limit && !wave.seek;
        if (bytes>Wave::limit || (bytes&7)) return false;
        const unsigned first=(Wave::limit-bytes)/8;
        // A repeated tail or head can cover an entire 8 MiB window.
        // Both arrays contain checked host words from closed mappings.
        return !__builtin_memcmp(prev.wave.payload+first,wave.payload,bytes);
    }
};

using Block=Transfer<dma::StreamWave>;
using RingBlock=Transfer<dma::RingWave>;
using DoubleBlock=Transfer<dma::DoubleWave>;

// Short runs keep every window in the driver. In long runs only the two
// windows needed for the next overlap check and the cursor history remain.
template<bool rolling,unsigned intervalNS=1000,bool flow=false,bool extended=false,bool doubled=false,bool eight=false>
struct Series {
    static_assert(!extended || flow);
    static_assert(!doubled || (rolling && intervalNS==400 && !flow && !extended));
    static constexpr bool doubleWindow=doubled;
    static_assert(!eight || (rolling && flow && (intervalNS==40 || intervalNS==20 || intervalNS==16 || intervalNS==12)));
    static constexpr int large=eight ? PXIeSweep8M:
        rolling && (intervalNS==32 || intervalNS==24 || intervalNS==20 || intervalNS==16) ? PXIeSweep2M:PXIeSweep512K;
    static_assert(!large || (flow && !extended && !doubled));
    static constexpr bool bulk=large || (rolling && (intervalNS==100 || intervalNS==80 || intervalNS==64 || intervalNS==40));
    static constexpr unsigned blockStep=eight ? PXIeEightBlockBytes:large ? PXIeLargeBlockBytes:bulk ? PXIeBulkBlockBytes:doubled ? PXIeDoubleBlockBytes:PXIeStreamBlockBytes;
    static constexpr unsigned boundary(unsigned i) {return 64+(i+1)*blockStep+overlap+margin;}
    static constexpr bool turns=bulk && flow;
    static_assert(!turns || !extended);
    static_assert(!flow || turns || (rolling && (intervalNS==1000 || (extended && intervalNS==5000))));
    static constexpr bool multiTurn=extended;
    static constexpr bool circular=flow;
    static_assert(bulk || intervalNS==1000 || (rolling && (intervalNS==400 || intervalNS==600 || intervalNS==2000 || intervalNS==4000 || intervalNS==5000 || intervalNS==10000)));
    static constexpr unsigned periodNS=intervalNS, divisor=periodNS*5u/4u;
    static constexpr unsigned bulkCount=intervalNS==100 ? PXIeBulk80Count:intervalNS==80 ? PXIeBulk100Count:
                                        intervalNS==64 ? PXIeBulk125Count:PXIeBulk200Count;
    static constexpr unsigned turnCount=eight ? (intervalNS==12 ? PXIeEight667Count:intervalNS==40 ? PXIeEight200Count:intervalNS==20 ? PXIeEight400Count:PXIeEight500Count):
                                        intervalNS==32 ? PXIeLarge250Count:intervalNS==24 ? PXIeLarge333Count:
                                        intervalNS==20 ? PXIeLarge400Count:intervalNS==16 ? PXIeLarge500Count:
                                        intervalNS==100 ? PXIeTurn80Count:intervalNS==80 ? PXIeTurn100Count:
                                        intervalNS==64 ? PXIeTurn125Count:PXIeTurn200Count;
    static constexpr unsigned capacity=turns ? turnCount:bulk ? bulkCount:doubled ? unsigned(PXIeDoubleCount):extended ? unsigned(PXIeLongFlowLimit):flow ? unsigned(PXIeFlowLimit):rolling ? unsigned(PXIeRingMaxCount) : count;
    static constexpr unsigned extent=rolling ? unsigned(PXIeRingStride) : span;
    // Rereading each head and tail consumes time but never advances the
    // pacing clock. The last ordinary block ends after the last rollover.
    static constexpr unsigned pacedBlocks=eight ? capacity-3u*((intervalNS==40 || intervalNS==12) ? 2:intervalNS==20 ? 5:7):capacity;
    static_assert(!eight || uint64_t(pacedBlocks)*blockStep/PXIeRingStride==(capacity-pacedBlocks)/3);
    static constexpr unsigned turnDeadline=intervalNS==12 ? PXIeFastDeadlineUS:intervalNS==16 ? PXIeLarge500DeadlineUS:PXIeTurnDeadlineUS;
    static constexpr unsigned cursorLimit=turns ? unsigned(uint64_t(turnDeadline)*8000u/intervalNS):
        extended ? unsigned(PXIeLongFlowCursorLimit):flow ? unsigned(PXIeFlowCursorLimit):extent;
    static constexpr unsigned timeout=turns ? turnDeadline:extended ? unsigned(intervalNS==5000 ? PXIeSlowFlowDeadlineUS:PXIeLongFlowDeadlineUS):flow ? unsigned(PXIeFlowDeadlineUS):rolling ? (unsigned(PXIeRingDeadlineUS)/1000u)*periodNS : deadline;
    static constexpr unsigned maxReads=turns ? unsigned(PXIeRingMaxReads):extended ? unsigned(PXIeLongFlowMaxReads):flow ? unsigned(PXIeFlowMaxReads):rolling ? PXIeRingMaxReads : PXIeStreamMaxReads;
    static constexpr unsigned maxWrites=turns ? unsigned(PXIeRingMaxWrites):extended ? unsigned(PXIeLongFlowMaxWrites):flow ? unsigned(PXIeFlowMaxWrites):rolling ? PXIeRingMaxWrites : PXIeStreamMaxWrites;
    static constexpr bool ring=rolling;
    static uint32_t pace(unsigned i) {
        return turns ? PXIeSweepAt(i,large).pace:flow ? PXIeFlowPace(i):blockStep*i;
    }
    static uint32_t ready(unsigned i) {
        return turns ? PXIeSweepAt(i,large).ready:flow ? PXIeFlowReady(i):boundary(i);
    }
    static bool within(unsigned i,unsigned raw) {
        return turns ? PXIeTurnWithin(i,raw,capacity):PXIeFlowWithin(i,raw,capacity);
    }
    static bool mayStop(unsigned n) {
        return n && (turns ? PXIeSweepComplete(n,large):!flow || PXIeFlowComplete(n));
    }
    // Select the transfer type at compile time, including the seek width.
    using Item=Transfer<dma::WaveTransfer<true,false,rolling,false,2,doubled,bulk,large>>;
    record::Result control;
    Point fresh{}, points[capacity+1]{};
    Item blocks[rolling ? 2 : count];
    Producer *producer=nullptr;
    launch::Receipt startProof{};
    bool jointStart() const {
        return rolling && producer && producer->startMode();
    }
    bool dualGate() const {return jointStart() && producer->gateMode();}
    // In this isolated stimulus only, A spends 30 ms settling the selected
    // bias after the hardware can start. At D6250 a second window may already
    // be filling when both cards have confirmed motion and released the line.
    // Keep all three zero latches, three active latches, the original first
    // seek address and full overlap checks. The limit is below 66 KiB.
    uint32_t freshLimit() const {
        const bool test=dualGate() && producer->pairedSelector==PXIeRingDuoStepTwenty &&
            PXIeDuoStepRole(startProof.marker) && startProof.marker==producer->launchTag;
        return bulk ? boundary(0):target(test?1:0);
    }
    bool stepStart() const {return rolling && producer && producer->stepTag;}
    bool quiet=false;
    // The front end has its own observation budget. A final independent
    // controller latch and two post-stop cursor reads must all agree.
    bool validQuiet() const {
        const auto &r=control;
        return (stepStart() || (dualGate() && producer->completeDuo())) && producer->waitExpired() && originOK() && !priorFiniteRounds &&
            !entered && !completed && !matched && !requestedStop && !startupPolls && !cursorPolls &&
            !stop1 && !stop2 && r.attempted && r.finished && !r.code && r.error==record::Error::none &&
            r.stage==record::Stage::final && r.flags==live::required && !r.rearmed &&
            !r.initialRecords && !r.initialRaw && !r.raw && !r.afterRaw && !r.records && !r.afterRecords &&
            r.before==1 && r.first==2 && r.state==2 && r.finalState==1 && r.seen==4 &&
            r.polls==1 && r.changes==1 && r.history[0]==0x102 && record::inputMatches(r.status,producer->heldTag>>10) &&
            !r.clockSteps && r.ratio==divisor && !r.emitted && r.sources==4 && r.routeTrace==15 &&
            !r.biasTrace && r.idlePolls>=3 && r.idlePolls<=384 &&
            r.readyPolls>=4 && r.readyPolls<=512 && r.configPolls>=4 && r.configPolls<=512 &&
            r.writes==48+startWrites()+2*(r.polls+r.idlePolls) &&
            r.reads==92+startReads()+r.polls+r.idlePolls+r.readyPolls+r.configPolls &&
            r.event==16 && r.finalControl==r.oldControl && r.finalEvent==r.oldEvent &&
            r.stoppedMask==dma::link::all && r.afterMask==r.stoppedMask &&
            r.elapsed>=40000 && r.elapsed<500000;
    }
    bool stepFresh() const {
        if (!stepStart() || !producer->stepReady() || startupPolls!=1 || fresh.status!=0xc03) return false;
        const auto word=producer->stepProof[2];
        return fresh.before>=uint32_t(word) && fresh.raw>=uint32_t(word>>32);
    }
    unsigned startReads() const {
        // The single-card analog stream uses its front controller for
        // the later setup check. Only the cold read is charged here.
        if (stepStart()) return 1;
        // Seven pin checks, four selector reads plus a cold read
        // for a pulse start, four or three quiet
        // latches, and exactly three moving cursor reads.
        if (dualGate()) {
            const auto &e=startProof;
            const unsigned emptyChecks=e.source && e.checks ? e.checks-unsigned(!e.expired):0;
            return e.activePolls+(e.source ? 67+e.checks+5*emptyChecks:63u);
        }
        return jointStart() ? (startProof.source ? 66u:59u)+startProof.activePolls : 0;
    }
    unsigned startWrites() const {
        // Each counts() also strobes the cursor once (seven on A, six on B).
        if (dualGate()) {
            const auto &e=startProof;
            const unsigned emptyChecks=e.source && e.checks ? e.checks-unsigned(!e.expired):0;
            return 2*e.activePolls+(e.source ? 25+2*e.checks+emptyChecks:19u);
        }
        return jointStart() ? (startProof.source ? 25u:16u)+2*startProof.activePolls : 0;
    }
    unsigned priorRecordings=0, previousStop=0, finiteSource=0;
    unsigned clockSelector() const {
        return rolling && !flow ? PXIeClockSelectorForLimit(requested):0;
    }
    bool clockPair() const {
        const unsigned which=clockSelector();
        if (which) return PXIeRingDivisor(which)==divisor;
        return rolling && (!flow || turns) && producer && !producer->duo && !stepStart() &&
            finiteSource==PXIeRingAfterFront && PXIeFrontClockShape(divisor,requested);
    }
    bool jointProfile() const {
        return jointStart() && intervalNS==5000 && producer->pairMatches() &&
               requested==PXIeRingLimit(producer->pairedSelector) &&
               flow==bool(PXIeFlowSelector(producer->pairedSelector)) &&
               (!flow || (extended && producer->flowMatches()));
    }
    bool originOK() const {
        if constexpr (rolling) {
            if (doubled!=(requested==PXIeDoubleCount) || bulk!=bool(PXIeBulkForLimit(requested))) return false;
            if constexpr (bulk) {
                if (!producer || producer->liveClockMethod!=PXIeBulkForLimit(requested) || producer->heldTag ||
                    producer->largeMapping!=large || requested!=capacity || producer->duo || stepStart() || jointStart() || !clockPair() ||
                    priorFiniteRounds || finiteSource!=PXIeRingAfterFront ||
                    !Journal::baseline(turns,priorRecordings,previousStop,producer->priorTurn)) return false;
            }
            if (producer && producer->duo) {
                if (priorRecordings!=producer->duoPrior || previousStop!=producer->duoStop) return false;
                if (priorRecordings && (priorRecordings>=PXIeDuoRepeatLimit || !Journal::fullDuoStop(previousStop) ||
                    producer->pairedSelector!=PXIeRingDuoTwenty || producer->heldTag || jointStart() ||
                    intervalNS!=5000 || requested!=PXIeRingFourCount || finiteSource!=PXIeRingAfterFront)) return false;
            }
            if constexpr (doubled) {
                if (!producer || producer->liveClockMethod!=PXIeRingDoubleOne || producer->heldTag ||
                    producer->duo || stepStart() || jointStart() || !clockPair() || priorRecordings ||
                    previousStop || priorFiniteRounds || finiteSource!=PXIeRingAfterFront) return false;
            }
            if (dualGate() && (stepStart() || !jointProfile() ||
                finiteSource!=PXIeRingAfterFront || priorRecordings || previousStop ||
                !PXIeDuoGatePositions(producer->launchTag,producer->heldTag,PXIeStampAPI))) return false;
            if (stepStart() && (!producer->stepShape() || flow ||
                intervalNS!=PXIeRingPeriodNS(producer->stepSelector) ||
                requested!=PXIeRingFourCount || finiteSource!=PXIeRingAfterFront ||
                priorRecordings || previousStop)) return false;
            if (producer && producer->heldTag &&
                (finiteSource!=PXIeRingAfterFront ||
                 (producer->duo && !pxieTomicDuoTagValid(producer->heldTag,PXIeStampAPI)) ||
                 !pxieTomicStreamTagValid(producer->heldTag,PXIeStampAPI))) return false;
            if (finiteSource==PXIeRingAfterFront) return priorFiniteRounds==0;
            return finiteSource<=PXIeRingAfterDepth &&
                priorFiniteRounds==(finiteSource==PXIeRingAfterDepth ? 1u : finiteSource);
        }
        return finiteSource==0;
    }
    unsigned requested=rolling ? 0u : count;
    bool requestedStop=false;
    Item &block(unsigned i) { return blocks[rolling ? (i&1) : i]; }
    uint32_t entered=0, completed=0, matched=0, stop1=0, stop2=0;
    uint32_t startupPolls=0, cursorPolls=0, priorFiniteRounds=0;
    Step stepAtStop=Step::entry;
    const Item *openWindow() const {
        if (accepted || entered>capacity || completed>=capacity || entered!=completed+1) return nullptr;
        return &blocks[rolling ? (completed&1) : completed];
    }
    bool accepted=false;
    bool validBlock(unsigned i) const {
        static_assert(!rolling);
        if (i>=count) return false;
        const auto &b=blocks[i];
        return points[i].raw>=target(i) && points[i+1].later(points[i]) &&
            b.begin>=points[i].after && b.end>b.begin && b.end<=points[i+1].before &&
            b.dataOK(i,priorFiniteRounds!=0) && (!i || b.follows(blocks[i-1]));
    }
    bool valid() const {
        const auto &r=control;
        const unsigned n=completed;
        if constexpr (turns) {
            if (quiet || !PXIeSweepComplete(n,large) || !within(n-1,stop1)) return false;
        } else if constexpr (flow) {
            if (requested!=capacity || priorRecordings || previousStop ||
                priorFiniteRounds || !producer || !producer->flowMatches() ||
                producer->header->limit!=capacity || producer->header->divisor!=divisor) return false;
            if (quiet) {
                if (!dualGate() || n || !producer->gateExpired()) return false;
            } else if (!PXIeFlowComplete(n) || !PXIeFlowWithin(n-1,stop1,capacity)) return false;
        }
        if (jointStart() && (!jointProfile() ||
            !startProof.ok() || startProof.source!=bool(PXIeDuoSource(producer->launchTag)) ||
            producer->armedAt!=startProof.arm || producer->armReturned!=startProof.armed ||
            startProof.marker!=(dualGate()?producer->launchTag:0u) || startProof.expired!=quiet ||
            startProof.loadMask!=(dualGate() ? producer->heldTag>>10:0u) ||
            n>capacity || startProof.end-startProof.begin>control.elapsed ||
            (!quiet && (startProof.gates[startProof.count()-1].ack-startProof.arm>fresh.before ||
                startProof.moving[2].raw>fresh.raw || startProof.end-startProof.arm<points[n].after ||
                startupPolls!=1)))) return false;
        if (dualGate() && !quiet && (!record::inputMatches(fresh.status,producer->heldTag>>10) ||
            points[n].status!=fresh.status || r.status!=fresh.status))
            return false;
        if (quiet) return validQuiet();
        if (stepStart() && (!stepFresh() || n>capacity || points[n].status!=0xc03 || r.status!=0xc03)) return false;
        if (!originOK() || !n || n>requested || requested>capacity || entered!=n ||
            matched!=(turns ? PXIeSweepMatches(n,large):flow ? PXIeFlowMatches(n):n-1) ||
            !fresh.valid(extent,timeout) || fresh.raw>=freshLimit()) return false;
        if constexpr (rolling) {
            if (!producer || !producer->completeDuo() || producer->next!=n || !producer->highWater ||
                producer->highWater>(bulk ? PXIeBulkSlots:doubled ? PXIeDoubleSlots:PXIeRingSlots) || requestedStop!=(n<requested) ||
                (requestedStop && !producer->stopping) || priorRecordings>=PXIeRingRounds ||
                !Journal::baseline(turns,priorRecordings,previousStop,producer->priorTurn) || (previousStop && fresh.raw>=previousStop) ||
                (r.initialRecords && (priorRecordings || !priorFiniteRounds)) || (r.initialRaw && r.initialRaw!=previousStop) ||
                (!flow && !Journal::possible(priorRecordings+1,stop1))) return false;
            const auto load=producer->heldTag>>10;
            if (load && (!record::inputMatches(fresh.status,load) ||
                !record::inputMatches(r.status,load) || points[n].status!=fresh.status)) return false;
            for (unsigned i=0;i<n;++i)
                if (((load || stepStart() || dualGate()) && points[i].status!=fresh.status) ||
                    points[i].raw<ready(i) ||
                    (flow && !within(i,points[i+1].raw)) ||
                    !points[i+1].later(points[i],cursorLimit,timeout)) return false;
        } else if (n!=count || requested!=count || requestedStop || producer || priorRecordings ||
                   previousStop || r.initialRaw) return false;
        if (!r.attempted || !r.finished || r.code || r.error!=record::Error::none ||
            r.stage!=record::Stage::final || r.flags!=live::required || !r.baselineOK() ||
            priorFiniteRounds>PXIeShotCount || r.rearmed!=(priorFiniteRounds!=0 || priorRecordings!=0) ||
            r.before!=1 || r.state!=5 || r.finalState!=1 || (r.seen!=32 && r.seen!=40) ||
            r.clockSteps!=(clockPair()?31u:0u) || r.ratio!=(divisor|(clockPair()?0x02000000u:0u)) ||
            r.status&0x100 || r.emitted || r.sources!=4 || r.routeTrace!=15 ||
            r.biasTrace!=PXIeStreamBiasProof || r.writes!=48+n+1+startWrites()+PXIeStreamBiasWrites+2*(r.polls+r.idlePolls)+(clockPair()?2:0) ||
            r.reads!=92+startReads()+5*(n+1)+r.polls+r.idlePolls+r.readyPolls+r.configPolls ||
            r.readyPolls<4+PXIeStreamBiasMinReads || r.polls<n+2 || r.polls>n+1+PXIeStreamStartupPolls ||
            r.event!=16 || r.finalControl!=r.oldControl || r.finalEvent!=r.oldEvent ||
            r.stoppedMask!=dma::link::all || r.afterMask!=r.stoppedMask ||
            stop1!=stop2 || stop1<points[n].raw || stop1>=cursorLimit || !points[0].later(fresh,extent,timeout)) return false;
        if (!startupPolls || startupPolls>PXIeStreamStartupPolls || cursorPolls!=n+1 ||
            r.polls!=startupPolls+cursorPolls || r.changes!=(startupPolls==1 ? 1u : 2u) ||
            r.history[0]!=(startupPolls==1 ? 0x105u : 0x103u) ||
            (startupPolls!=1 && r.history[1]!=((startupPolls<<8)|5))) return false;
        if (r.reads>maxReads || r.writes>maxWrites) return false;
        if constexpr (!rolling) {
            for (unsigned i=0;i<count;++i) if (!validBlock(i)) return false;
        }
        return true;
    }
    void summary(uint64_t *v) const {
        v[0]=dma::pair(entered,completed);
        v[1]=dma::pair(matched,accepted);
        v[2]=dma::pair(stop1,stop2);
        v[3]=dma::pair(divisor,PXIeStreamNormalADC);
        v[4]=dma::pair(blockStep,overlap);
        v[5]=dma::pair(extent,timeout);
        fresh.report(v+6);
        v[9]=dma::pair(startupPolls,cursorPolls);
        v[10]=priorFiniteRounds;
        for (unsigned i=11;i<16;++i) v[i]=0;
        if constexpr (rolling) {
            const uint32_t tag=producer?producer->heldTag:0;
            v[10]=dma::pair(Journal::sequence(finiteSource,priorRecordings)|(tag<<16),previousStop);
            v[11]=dma::pair(requested,requestedStop);
            if (producer) v[12]=dma::pair(producer->highWater,producer->publishedAck);
            if (completed<=capacity) points[completed].report(v+13);
        }
    }
    // This is the only publication of the final controller status. The
    // release store in finish() makes all three report vectors visible.
    void seal(uint64_t *out) const {
        static_assert(rolling);
        summary(out);
        auto &h=*producer->header;
        for (unsigned i=0;i<16;++i) h.summary[i]=out[i];
        control.meta(h.control);
        h.control[1]=dma::pair(control.flags,accepted);
        control.trace(h.trace);
        h.trace[6]=dma::pair(PXIeRecordPoints,extent);
        h.trace[7]=dma::pair(divisor,blockStep);
        // Only the first two change records are occupied in a valid stream.
        if (stepStart() && accepted) {
            for (unsigned i=0;i<3;++i) h.trace[11+i]=producer->stepProof[i];
        } else if (clockPair() && accepted) {
            h.trace[11]=dma::pair(control.clockSteps,control.ratio);
            h.trace[12]=dma::pair(0xe801e848u,0x6801e848u);
            h.trace[13]=dma::pair(0x32000000u|divisor,0x0a000000u|divisor);
        }
        producer->finish(accepted);
    }
    void progress(unsigned i,uint64_t *v) const {
        static_assert(!rolling);
        v[0]=dma::pair(i,blockStep*i);
        v[1]=dma::pair(blocks[i].begin,blocks[i].end);
        points[i].report(v+2);
        points[i+1].report(v+5);
        for (unsigned j=8;j<16;++j) v[j]=0;
    }
};

using Session=Series<false>;
using LongSession=Series<true>;

// The read port may be stopped and repositioned independently of ARM.
// Every new read must be behind a latched write cursor, within slot 0,
// with the reference still pending and no fault on the timing engine.
template<class PCI,class Timer,class State=Session>
struct Run {
    static constexpr unsigned extent=State::cursorLimit, timeout=State::timeout;
    static constexpr auto mode=State::turns ? record::Layout::bulkTurns:
        State::multiTurn ? record::Layout::multiTurn : State::circular ? record::Layout::circular : State::ring ? record::Layout::ring : record::Layout::standard;
    record::Capture<PCI,Timer,true,true,mode,State::periodNS> capture;
    State &s;
    record::Result &r;
    uint64_t epoch=0;
    uint32_t startDelay=0;
    // The two launch paths are limited to paired D6250 profiles.
    static constexpr bool canStep=State::ring && !State::circular &&
        (State::periodNS==10000 || State::periodNS==5000);
    static constexpr bool canStart=State::ring && State::periodNS==5000;
    using Capture=decltype(capture);
    launch::Path<Capture,true> tx;
    launch::Path<Capture,false> rx;
    preview::Feed *feed=nullptr;
    Front<PCI,Timer> *front=nullptr;

    Run(PCI *pci,uint8_t bar,Timer &timer,State &state,uint32_t *online):
        capture{pci,bar,timer,state.control,online},s(state),r(state.control),
        tx(capture,s.startProof,nullptr),rx(capture,s.startProof,nullptr) {}
    bool command(uint16_t expected) {
        uint16_t value=0xffff;
        capture.pci->ConfigurationRead16(4,&value);
        return value==expected || r.fail(record::Error::command);
    }
    bool set(uint16_t value) {
        capture.pci->ConfigurationWrite16(4,value);
        return command(value);
    }
    uint32_t elapsed() const {
        uint64_t v=capture.timer.nowUS()-epoch;
        return v>UINT32_MAX ? UINT32_MAX : uint32_t(v);
    }
    bool timely() {
        return capture.available() && (elapsed()<timeout || r.fail(record::Error::timeout));
    }
    bool sample(Point &p,bool first=false) {
        using namespace record;
        if (!command(2)) return false;
        // Reserve all per-window latches and the independent final latch.
        // State 3 can only be observed while waiting for the very first 5.
        auto &used=first ? s.startupPolls : s.cursorPolls;
        const unsigned limit=first ? unsigned(PXIeStreamStartupPolls) : s.requested+1;
        while (used<limit && timely()) {
            ++used;
            ++r.polls;
            if (!capture.put(0x20184,0x28) || !capture.get(0x201a0,r.state)) return false;
            if (r.polls==1) r.first=r.state;
            if (r.state!=5 && (!first || r.state!=3)) return r.fail(Error::state);
            r.observe();
            r.seen|=1u<<r.state;
            if (!capture.put(0x20184,8)) return false;
            if (r.state==5) {
                p.state=r.state;
                p.before=elapsed();
                uint64_t raw,done;
                if (!capture.counts(raw,done)) return false;
                p.after=elapsed();
                if (raw>=extent || done) return r.fail(Error::count);
                p.raw=uint32_t(raw);
                if (!capture.get(0x201f8,r.status) || (r.status&0x100) ||
                    (s.stepStart() && !record::inputMatches(r.status,0)) ||
                    (front && front->profile.loadMask && r.status!=front->readyStatus))
                    return r.fail(Error::status);
                p.status=r.status;
                return (timely() && p.valid(extent,timeout)) || r.fail(Error::count);
            }
            capture.timer.pause();
        }
        return r.fail(Error::timeout);
    }
    bool take(unsigned i,bool final=false) {
        auto &p=s.points[i];
        if (!sample(p) || !p.later(i ? s.points[i-1] : s.fresh,extent,timeout) ||
            (!final && p.raw<State::ready(i))) return r.fail(record::Error::count);
        if constexpr (State::circular) {
            // The following latch brackets the entire preceding DMA, including
            // discarded bytes in the repeated reads at the turn.
            if ((i && !State::within(i-1,p.raw)) || (!final && !State::within(i,p.raw)))
                return r.fail(record::Error::count);
        }
        return true;
    }
    bool finalWait() {
        if (!command(2) || !s.producer->waitExpired() || !capture.put(0x20184,0x28) ||
            !capture.get(0x201a0,r.state) || (r.state!=10 && !capture.put(0x20184,8))) return false;
        ++r.polls;
        if (r.state!=2) return r.fail(record::Error::state);
        r.first=r.state;
        r.seen=1u<<r.state;
        r.observe();
        if (!capture.counts(r.raw,r.records) || r.raw || r.records ||
            !capture.get(0x201f8,r.status) || !record::inputMatches(r.status,s.producer->heldTag>>10))
            return r.fail(record::Error::count);
        s.quiet=true;
        s.stepAtStop=Step::release;
        return true;
    }
    bool prepareStream() {
        using namespace record;
        if constexpr (canStep) {
            if (s.stepStart()) {
                if (!front || !front->ready() || front->gate.tag!=s.producer->stepTag ||
                    !command(2)) return r.fail(Error::context);
                return launch::prepareSelector(capture,front->gate.state[0],r);
            }
        }
        if constexpr (canStart) {
            if (s.jointStart() && !s.dualGate()) {
                if (!command(2)) return r.fail(Error::context);
                return launch::preparePulse(capture,s.startProof,r);
            }
        }
        return capture.prepare();
    }
    template<class Read>
    bool acquire(Read &read, bool &decoded) {
        using namespace record;
        s.stepAtStop=Step::prepare;
        if (!prepareStream()) return false;
        if (front && !front->apply()) {
            if (front->c.lost) capture.lost=true;
            return r.fail(Error::context);
        }
        if constexpr (State::turns && State::periodNS==12) {
            if (!front || !front->prepared || front->phase!=3 || !capture.accountSetup(front->setupUS))
                return r.fail(Error::context);
        }
        auto live=[&] { return capture.available(); };
        if constexpr (State::ring) {
            if (s.producer->duo && (!command(2) || !s.producer->awaitTurn(1,capture.timer,live)))
                return r.fail(Error::timeout);
        }
        s.stepAtStop=Step::arm;
        if (s.stepStart()) {
            if constexpr (canStep) {
                if (!front || !command(2) ||
                    !front->stepStart(*s.producer,epoch,[&]{return capture.arm();})) {
                    if (front && front->c.lost) capture.lost=true;
                    return r.fail(Error::context);
                }
                // The first moving sample is a conservative upper bound on
                // the hardware start. Never subtract the bias settle time.
                if (front->gate.quiet()) return finalWait();
                startDelay=front->gate.delay();
            } else return r.fail(Error::context);
        } else if (s.jointStart()) {
            if constexpr (canStart) {
                auto &p=*s.producer;
                if (!command(2) || !p.startFresh()) return r.fail(Error::context);
                if (s.dualGate()) {
                    if (!front || front->paired!=p.launchTag || front->watching!=bool(PXIeDuoSource(p.launchTag)))
                        return r.fail(Error::context);
                    if (front->profile.loadMask!=(p.heldTag>>10)) return r.fail(Error::context);
                    s.startProof.loadMask=front->profile.loadMask;
                    s.startProof.marker=p.launchTag;
                    if (front->watching) {
                        s.startProof.low=front->profile.low[front->channel];
                        s.startProof.high=front->profile.high[front->channel];
                    }
                }
                auto enter=[&](auto &path) {
                    path.page=PXIeDuoStartGates(p.control);
                    auto *after=s.dualGate()?nullptr:&s.startProof.streamSetup;
                    return path.select([&] {return front && front->prepareStep();},after) &&
                           path.start([&](unsigned n) {return front && front->centerStep(n);});
                };
                if (!(PXIeDuoSource(p.launchTag) ? enter(tx):enter(rx))) return r.fail(Error::context);
                const auto &e=s.startProof;
                epoch=p.armedAt=e.arm;
                p.armReturned=e.armed;
                if (!p.saveStart(e,false)) return r.fail(Error::context);
                if (e.expired) return finalWait();
                // Anchor analog pacing to the first moving latch. Keep
                // the actual ARM time for host timestamps on both paths.
                startDelay=e.gated()?e.moving[0].us:uint32_t(e.gates[e.source ? 2:1].ack-epoch);
            } else return r.fail(Error::context);
        } else {
            epoch=capture.timer.nowUS();
            if (!capture.arm(s.previousStop,State::turns ? s.producer->priorTurn:0)) return r.fail(Error::count);
            if constexpr (State::ring) {
                if (s.producer->duo) {
                    s.producer->armedAt=epoch;
                    s.producer->armReturned=capture.timer.nowUS();
                }
            }
        }
        if constexpr (State::ring) {
            if (s.producer->duo && (!epoch || s.producer->armReturned-epoch>=PXIeDuoMaxArmGapUS))
                return r.fail(Error::timeout);
        }
        // The initial 1024 groups take longer at lower rates. Preserve the
        // poll budget and the original validation of state 5 and fresh data.
        if constexpr (State::periodNS>1000) {
            if (!s.jointStart() && !s.stepStart()) capture.timer.delayUS((State::periodNS/1000-1)*1024u);
        }
        s.stepAtStop=Step::first;
        if (!sample(s.fresh,true) || s.fresh.raw>=s.freshLimit() ||
            (s.stepStart() && (!s.stepFresh() || s.fresh.before<front->gate.elapsedUS)) ||
            (s.jointStart() && (s.startupPolls!=1 || s.fresh.raw<s.startProof.moving[2].raw)))
            return r.fail(Error::count);
        // At higher rates the ARM call itself may take longer than the
        // 1,152-group lead. Anchor pacing to the first completed, active
        // hardware latch. Keep absolute deadlines and the full cursor guard.
        if constexpr (State::bulk) startDelay=s.fresh.after;
        for (unsigned i=0;i<s.requested;++i) {
            if constexpr (State::ring) {
                s.stepAtStop=Step::credit;
                // A full but valid bulk queue has the remaining scheduled
                // wait to drain. Never extend a deadline or issue another
                // hardware read while that credit is outstanding.
                if (s.producer->credit(i)==Producer::Credit::invalid) return r.fail(Error::count);
                if (s.producer->stopping && State::mayStop(i)) { s.requestedStop=true; break; }
            }
            // Each group is eight bytes at the selected nominal period.
            // Time alone is never considered evidence of valid payload.
            // Round upward once, after multiplying the absolute group index.
            // Rounding each window accumulates drift on fractional us clocks.
            s.stepAtStop=Step::pace;
            constexpr uint64_t ns=State::periodNS;
            static_assert(((1152+uint64_t(State::blockStep)*State::pacedBlocks/8)*ns+999)/1000<timeout);
            const auto start=State::pace(i);
            const auto when=startDelay+uint32_t(((1152+(start+State::blockStep)/8)*ns+999)/1000);
            uint32_t now=elapsed();
            if constexpr (State::multiTurn || State::doubleWindow) {
                // Later turns and 7,680-group windows have longer waits. Split a long wait once
                // so a disconnect is checked before waiting for the head.
                constexpr uint32_t quantum=5*State::periodNS;
                if (now<when && when-now>quantum) {
                    capture.timer.delayUS(quantum);
                    if (!timely()) return false;
                    now=elapsed();
                    if (now<when && when-now>quantum) return r.fail(Error::timeout);
                }
            }
            if constexpr (State::bulk) {
                // An 8 MiB mapping can span more than 39 ms. The clock is always
                // re-sampled between waits, with PCI bus mastering off.
                while (now<when && when-now>2000) {
                    capture.timer.delayUS(2000);
                    const auto next=elapsed();
                    if (next<=now || !timely()) return r.fail(Error::timeout);
                    now=next;
                }
            }
            if (now<when) capture.timer.delayUS(when-now);
            if constexpr (State::bulk) {
                s.stepAtStop=Step::credit;
                const auto credit=s.producer->credit(i);
                if (credit==Producer::Credit::invalid) return r.fail(Error::count);
                if (s.producer->stopping && State::mayStop(i)) { s.requestedStop=true; break; }
                if (credit!=Producer::Credit::ready) return r.fail(Error::count);
            }
            if constexpr (State::ring) {
                if (s.producer->duo) {
                    // A turn is always awaited with bus mastering off,
                    // before this window's cursor or address is selected.
                    if (!command(2) || !s.producer->awaitTurn(i+2,capture.timer,live))
                        return r.fail(Error::timeout);
                    if (s.producer->stopping) { s.requestedStop=true; break; }
                }
            }
            // The 64 ms burst fits in the first board slot. The previous
            // DMA is closed. Release and verify the output before reading
            // the next cursor, including on error or a host stop request.
            if constexpr (State::ring && !State::circular && State::periodNS==400 && !State::doubleWindow) {
                if (front && front->probeRequested && i==ProbePulse::window) {
                    if (!timely() || !command(2) || !record::inputMatches(s.fresh.status,0) ||
                        !record::inputMatches(s.points[i-1].status,0) || !front->probeBurst(epoch) ||
                        !timely() || !command(2)) {
                        if (front->c.lost) capture.lost=true;
                        return r.fail(Error::unsafe);
                    }
                }
            }
            s.stepAtStop=Step::cursor;
            if constexpr (State::doubleWindow) {
                if (elapsed()>=when+PXIeDoubleLagUS) return r.fail(Error::timeout);
            }
            if (!timely() || !take(i) || !set(0)) return false;
            decoded=false;
            s.stepAtStop=Step::begin;
            auto &b=s.block(i);
            if constexpr (State::bulk) {
                // No full-size stack temporary. The DMA target is still
                // freshly seeded. This private copy is readable only after
                // a complete validated transfer into it.
                b.wave.resetStreamWindow();
                b.begin=b.end=0;
            } else if constexpr (State::ring) b=typename State::Item{};
            auto &w=b.wave;
            w.activeWindow=true;
            w.streamBlock=i;
            w.resuming=i!=0 || r.rearmed;
            w.circular=State::circular;
            w.multiTurn=State::multiTurn;
            w.seek=b.expectedSeek(i);
            if (!w.begin() || !timely()) return r.fail(Error::context);
            s.stepAtStop=Step::transfer;
            ++s.entered;
            b.begin=elapsed();
            read(w);
            b.end=elapsed();
            s.stepAtStop=Step::decode;
            // No BAR write if the transfer left master enabled or the
            // binding vanished. Quarantined mappings stay with the driver.
            if (!__atomic_load_n(capture.online,__ATOMIC_ACQUIRE) || !command(0) || !set(2)) return false;
            decoded=true;
            s.stepAtStop=Step::duration;
            if (!timely() || b.end<=b.begin) return r.fail(Error::context);
            if constexpr (State::doubleWindow) {
                if (b.end>=when+PXIeDoubleLagUS) return r.fail(Error::timeout);
            }
            s.stepAtStop=Step::mode;
            if (w.circular!=State::circular || w.multiTurn!=State::multiTurn) return r.fail(Error::context);
            s.stepAtStop=Step::data;
            if (!b.dataOK(i,r.rearmed)) return r.fail(Error::context);
            s.stepAtStop=Step::seam;
            if (i && !b.follows(s.block(i-1))) return r.fail(Error::count);
            // Only verified, closed windows may leave the acquisition loop.
            // Ring copies can only be reused after an explicit acknowledgment.
            if constexpr (State::ring) {
                s.stepAtStop=Step::order;
                if (b.begin<s.points[i].after || (i && s.block(i-1).end>s.points[i].before))
                    return r.fail(Error::context);
                s.stepAtStop=Step::publish;
                if (!i && front && s.clockPair() && !s.clockSelector() && s.finiteSource==PXIeRingAfterFront &&
                    front->phase==3 && front->prepared && !front->watching && !front->serial.uncertain &&
                    front->atArm==front->serial.writes) {
                    const auto &bias=front->profile.bias;
                    const unsigned centers=bias[0][analog::center] | (uint32_t(bias[1][analog::center])<<16);
                    s.producer->liveClock(s.priorRecordings+1,front->key(),centers,r.clockSteps,r.ratio);
                }
                if (!s.producer->publish(i,b,s.points[i])) return r.fail(Error::context);
            } else if (feed) {
                s.stepAtStop=Step::publish;
                if (!feed->append(i,s.points[i].raw,b.end,w.payload)) return r.fail(Error::context);
            }
            if (i && (!State::circular || (State::turns ? PXIeSweepAt(i,State::large).part:PXIeFlowPart(i))!=2)) ++s.matched;
            ++s.completed;
        }
        s.stepAtStop=Step::finalCursor;
        if (!take(s.completed,true) || s.block(s.completed-1).end>s.points[s.completed].before) return false;
        s.stepAtStop=Step::release;
        r.raw=s.points[0].raw;
        r.afterRaw=s.points[s.completed].raw;
        r.records=r.afterRecords=0;
        return true;
    }
    bool stopped(uint32_t &position) {
        uint64_t raw,done;
        if (!capture.counts(raw,done) || done || raw>=extent) return r.fail(record::Error::count);
        position=uint32_t(raw);
        return true;
    }
    template<class Read>
    void run(bool valid,Read &read) {
        using namespace record;
        if (!r.begin()) return;
        r.rearmed=s.priorFiniteRounds!=0 || s.priorRecordings!=0;
        capture.start=capture.timer.nowUS();
        if constexpr (State::ring) {
            valid=valid && !feed && s.producer && s.requested<=State::capacity &&
                  State::doubleWindow==(s.requested==PXIeDoubleCount) &&
                  State::bulk==bool(PXIeBulkForLimit(s.requested)) &&
                  (!State::bulk || (front && front->key()==1000 && s.originOK())) &&
                  (!State::doubleWindow || (front && front->key()==1000 && s.originOK())) &&
                  (!s.jointStart() || (canStart && s.producer->duo && s.producer->startFresh() &&
                   s.jointProfile())) &&
                  (!s.producer->duo || (PXIeDuoShape(State::divisor,s.requested) &&
                   !s.priorFiniteRounds && (!s.priorRecordings ? !s.previousStop:front && front->key()==1000) &&
                   s.finiteSource==(front ? PXIeRingAfterFront:0))) &&
                  s.priorRecordings<PXIeRingRounds && Journal::baseline(State::turns,s.priorRecordings,s.previousStop,s.producer->priorTurn) &&
                  (State::circular && !State::turns ? (s.requested==State::capacity && s.producer->flowMatches() &&
                    !s.priorRecordings && !s.priorFiniteRounds && !s.previousStop) :
                   s.requested==PXIeRingMaxCount || s.clockPair() ||
                   (State::periodNS==400 ? (s.requested==PXIeRingOneCount || s.requested==PXIeRingTwoCount) :
                    State::periodNS==600 ? s.requested==PXIeRingTwoCount :
                    (s.requested==PXIeRingFourCount || (State::periodNS==1000 && s.requested==PXIeRingTenCount)))) &&
                  s.producer->available(0) && s.producer->header->limit==s.requested &&
                  s.producer->header->divisor==State::divisor;
        } else valid=valid && s.requested==count && !s.priorRecordings && !s.previousStop;
        valid=valid && (front ? State::ring && s.finiteSource==PXIeRingAfterFront &&
            s.producer && front->ready() && front->tag==s.producer->heldTag &&
            front->gate.tag==s.producer->stepTag && front->paired==(s.dualGate()?s.producer->launchTag:0u)
            : s.finiteSource!=PXIeRingAfterFront && !s.dualGate());
        if (s.stepStart() && (!canStep || !front || !s.originOK() || s.producer->stepProof[0] ||
            s.producer->stepProof[1] || s.producer->stepProof[2])) valid=false;
        if (front && front->probeRequested)
            valid=valid && State::ring && !State::circular && !State::doubleWindow && !State::bulk &&
                State::periodNS==400 && s.requested==PXIeRingOneCount && s.clockPair() &&
                !s.priorFiniteRounds && !s.producer->duo && !s.stepStart() && front->canProbe();
        if (s.clockPair()) {
            valid=valid && front && !s.priorFiniteRounds && !s.producer->duo && !s.stepStart() &&
                (!s.clockSelector() || PXIeClockRequest(s.clockSelector(),s.priorRecordings+1,front->key()));
            capture.clockPair=valid;
        }
        if (!valid || !s.originOK() || s.priorFiniteRounds>PXIeShotCount || !capture.available() || !command(0)) r.fail(Error::context);
        else {
            bool decoded=set(2);
            const bool success=decoded && acquire(read,decoded);
            if (!success) r.fail(Error::context);
            if (decoded && !capture.lost && command(2)) {
                // A stalled serial command must not be followed by another
                // ADC write. Controller stop and PCI restore are independent.
                if (front && front->serial.uncertain) capture.serialTouched=false;
                if constexpr (canStart) if (tx.driving) tx.abortDrive();
                capture.cleanup();
                if constexpr (canStart) {
                    if (s.jointStart()) {
                        const bool source=PXIeDuoSource(s.producer->launchTag);
                        if ((source ? tx.changed:rx.changed) && !(source ? tx.restore():rx.restore()))
                            r.fail(Error::restore);
                        if (success && !s.producer->saveStart(s.startProof,true)) r.fail(Error::restore);
                    }
                }
                if (success && (r.flags&healthy) && (!stopped(s.stop1) || !stopped(s.stop2) ||
                    s.stop1!=s.stop2 || s.stop2<s.points[s.completed].raw)) r.fail(Error::count);
                if (success && s.quiet && !capture.lost && r.error==Error::none) {
                    r.afterRaw=s.stop2;
                    // stopped() validates zero completed records for both reads.
                    r.afterRecords=0;
                    if (s.stop1 || s.stop2) r.fail(Error::count);
                }
            }
            if (front && front->r.attempted && (!decoded || capture.lost || !(r.flags&idle) ||
                !command(2) || !front->release())) r.fail(Error::restore);
            if ((decoded ? set(0) : command(0))) r.flags|=record::restored;
            else r.fail(Error::restore);
        }
        r.finished=true;
        const uint64_t us=capture.timer.nowUS()-capture.start;
        r.elapsed=us>UINT32_MAX ? UINT32_MAX : uint32_t(us);
        r.stage=Stage::final;
        if (r.error==record::Error::none) s.stepAtStop=Step::summary;
        if constexpr (State::turns && State::periodNS==12) {
            if (!front || capture.frontSetupUS!=front->setupUS ||
                us>=uint64_t(timeout)+150000+capture.frontSetupUS)
                r.fail(Error::timeout);
        }
        s.accepted=s.valid() && (!front || front->ok());
        if (!s.accepted) r.fail(Error::context);
    }
};
} // namespace topaz::stream
