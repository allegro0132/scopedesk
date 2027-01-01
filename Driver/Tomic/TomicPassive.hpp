#pragma once
#include "TomicSense.hpp"
#include "TomicFullBatch.hpp"
#include "../../Shared/Headers/ModuleRoute.h"

// A non-injected, bounded hardware-edge acquisition. The passive endpoint
// shares the fixed front-end setup, not the step-test source. The
// virtual PCI model exercises it without an IOUserClient selector.
namespace topaz::analog::passive {
namespace fast=fullRate;
namespace link=dma::link;
constexpr unsigned words=PXIeInputWords;
constexpr uint32_t marker=PXIeInputMarker;
enum class Status:uint32_t { fresh, failed, expired, recorded };
constexpr uint32_t deadlineUS=PXIeInputDefaultUS,periodUS=500,limitPolls=81;
static_assert(PXIeInputDefaultUS==periodUS*(limitPolls-1) &&
              PXIeInputMediumUS==1250*(limitPolls-1) && PXIeInputLongUS==2500*(limitPolls-1));
static_assert(9ull*PXIeCrossStride<=UINT32_MAX && 9ull*PXIeCrossStride>210000ull*10000 &&
              5ull*PXIeCrossStride>110000ull*10000);
constexpr uint64_t counterLimit=2ull*PXIeCrossStride;
static_assert(PXIeEventWordCount==10 && PXIeEventBytes==88 && PXIeCrossDivisor==1);
// The user requests exactly one wait per call. An ordinal alone cannot
// authorize the hardware path. The preceding cursor lives in the lease.
struct Wait {
    unsigned number=0;
    uint32_t cursor=0;
    record::Holdoff holdoff{};
    // A completed acquisition and an empty wait have different hardware baselines.
    // Only the service can furnish the last reference of a committed set.
    bool series=false;
    uint64_t previous=0;
    unsigned window=0;
    constexpr unsigned deadline() const {
        return !window ? PXIeInputDefaultUS:window==1 ? PXIeInputMediumUS:PXIeInputLongUS;
    }
    constexpr unsigned period() const {return deadline()/(limitPolls-1);}
    constexpr bool shared() const {
        return !number && !cursor && !series && !previous && record::jointWindow(window) && holdoff.joint();
    }
    // The latched byte offset is cumulative and can span several wraps.
    // Prove it fits both 32-bit receipt fields before encoding it.
    constexpr uint64_t cursorBound() const {
        return !window ? counterLimit:uint64_t(window==1 ? 5:9)*PXIeCrossStride;
    }
    constexpr unsigned pollWord(unsigned polls) const {
        return polls | (window ? period()<<16:0u);
    }
    // Reject an impossibly early completion before granting the first
    // timestamp credit. A later check also includes the actual gaps.
    constexpr bool fitsElapsed(unsigned slots, uint32_t us) const {
        const auto aperture=uint64_t(PXIeCrossPreTicks)+PXIeCrossPostTicks;
        const auto spacing=holdoff.ticks()>aperture ? holdoff.ticks():aperture;
        return !window || (slots && uint64_t(us)*157+512>=aperture+(slots-1)*spacing);
    }
    bool valid(unsigned slots) const {
        if (!holdoff.valid(slots,window)) return false;
        if (window && (PXIeStampAPI<PXIeInputWindowAPI || window>2 || number ||
                       cursor || series || previous)) return false;
        // A numbered 16-slot wait has the same quiet expiry and latched
        // cursor requirements as shorter records. Only longer, unnumbered
        // single arms support an explicit holdoff at this depth.
        if (slots==16 && (PXIeStampAPI<0x516000bfu ||
                          (number && PXIeStampAPI<0x516000e0u))) return false;
        if (series) return PXIeStampAPI>=0x516000a3u && !cursor &&
            (slots==2 || (PXIeStampAPI>=PXIeInputSeriesDepthAPI &&
             (slots==1 || slots==4 || slots==8 || slots==16))) &&
            number>=1 && number<=PXIeInputArmLimit && (number==1 ? !previous :
            (previous>PXIeCrossPreTicks && previous<(uint64_t(1)<<61)));
        if (previous) return false;
        if (number>PXIeInputArmLimit || (number && PXIeStampAPI<0x5160009cu)) return false;
        return number<=1 ? !cursor : cursor>=64 && cursor<counterLimit && !(cursor%8);
    }
    unsigned tag(unsigned base) const {return holdoff.tag(base) | (window*PXIeInputWindowTag) | (number<<4) | (series ? unsigned(PXIeInputSeriesTag):0u);}
    bool operator==(Wait w) const {return number==w.number && cursor==w.cursor && holdoff.code==w.holdoff.code &&
        series==w.series && previous==w.previous && window==w.window;}
};
static_assert(PXIeInputArmLimit==4 && PXIeInputRenewable==128 && PXIeStampAPI>=0x5160009cu);
// Carry the active read and the return to high impedance in the
// receipt. With no 50-ohm inputs the original encoding is unchanged.
constexpr uint32_t sealedStatus(unsigned mask) {
    return record::inputStatus(mask)|(mask ? 0xc03u<<16:0u);
}
// The receiver can latch 14 during a slot transition (v360, arm 111).
// k9947 releases that snapshot with 8. It is not a ready, progress,
// completion or cancel sample. The state lasts about 2 us at the end of
// each record. A held Live receiver can also be caught in shorter states
// between these (9 on v411, arm 3384). Look again, master off, until the
// state is settled: at most once per finished record for 14, and twice per
// slot for all others. A state that does not pass is a fault.
// A backplane listener still requires its verified state-5 ticket.
// A local comparator may transition before the first poll.
// Preserve the raw detour separately from the periodic status history.
constexpr uint32_t holdoffState=13;
struct LatchRules {
    unsigned records=1;   // slots of this arm
    bool spaced=false;    // a pair with a holdoff
    bool live=false;      // any state in between, not only 14
    bool local=false;     // no other card depends on the time of this look
    constexpr unsigned limitUS() const {return local ? 100000u:1000u;}
};
struct ListenerLatch {
    using Rules=LatchRules;
    uint32_t after=0,elapsedUS=0,count=0,others=0,passed=0;
    static constexpr unsigned waitUS=5;
    // A pair may leave the first record straight into its holdoff.
    static constexpr bool settled(uint32_t state,bool spaced) {
        return state==3 || state==5 || state==6 || state==10 || (spaced && state==holdoffState);
    }
    // 0 and 1 mean that the engine is not armed.
    static constexpr bool between(uint32_t state,bool live) {
        return state==14 || (live && state>=2 && state<=16 && state!=holdoffState && !settled(state,false));
    }
    template<class Clock,class Read>
    bool resolve(uint32_t &state,bool ticket,uint64_t epoch,uint32_t deadline,Clock &clock,Read read,Rules rules={}) {
        if (!between(state,rules.live)) return true;
        const auto start=clock.nowUS();
        uint64_t end=start;
        do {
            const auto from=end;
            if (!ticket || from-epoch+waitUS>=deadline ||
                (state==14 ? count>=rules.records:others>=2*rules.records)) return false;
            ++(state==14 ? count:others);
            passed|=1u<<state;
            after=state;
            clock.delayUS(waitUS);
            const auto at=clock.nowUS();
            if (at<from+waitUS || at-start>=rules.limitUS() || at-epoch>=deadline || !read()) return false;
            end=clock.nowUS();
            after=state;
            if (end<at || end-start>=rules.limitUS() || end-epoch>=deadline) return false;
        } while (rules.live && between(state,true));
        if (!settled(state,rules.spaced)) return false;
        elapsedUS=uint32_t(end-start);
        return true;
    }
    // No more ends of a record than finished records.
    bool valid(bool eligible,uint64_t records,Rules rules={}) const {
        if (!count && !others) return !after && !elapsedUS && !passed;
        return eligible && count<=records && others<=(rules.live ? 2*rules.records:0) &&
            elapsedUS>=waitUS && elapsedUS<rules.limitUS() && settled(after,rules.spaced) &&
            bool(passed&(1u<<14))==bool(count) && bool(passed&~(1u<<14))==bool(others);
    }
};
template<unsigned slots> struct SlotOutcome {
    static_assert(slots==1 || slots==2 || slots==4 || slots==8 || slots==16);
    static constexpr unsigned wordCount=48+dma::EventBatch<slots>::traceWords;
    static constexpr unsigned successMarker=slots==1 ? PXIeSingleMarker:slots==2 ? marker:slots==4 ? PXIeFourMarker:slots==8 ? PXIeEightMarker:PXIeSixteenMarker;
    static constexpr unsigned expiryMarker=slots==1 ? PXIeSingleExpired:slots==2 ? PXIeInputExpired:slots==4 ? PXIeFourExpired:slots==8 ? PXIeEightExpired:PXIeSixteenExpired;
    record::Origin origin{};
    Wait wait{};
    unsigned markerFor(unsigned tag) const {return wait.tag(origin.marker(tag));}
    bool baseline() const {
        const auto &e=frontend.edge;
        const auto &r=e.control;
        if (!wait.valid(slots) || r.quietCursor!=wait.cursor || r.rearmed!=bool(wait.cursor || wait.previous || r.handoff.active())) return false;
        if (r.handoff.active())
            return !r.handoff.fromBuffer && !wait.previous && !wait.cursor && !r.resumedInputDepth &&
                r.handoff.matches(r.initialRaw,r.initialRecords) && e.admissibleRoute() &&
                (!wait.series || (e.before.input==2 && !e.before.route) || idleReceiver(e.before));
        if (wait.previous)
            return !r.initialRaw && (slots==2 ? (!r.resumedInputDepth && r.baselineOK()) :
                r.template resumedInputBaseline<slots>()) && e.previousReceiver==analogIdleRX &&
                idleReceiver(e.before) && e.admissibleRoute();
        if (r.resumedInputDepth || (wait.series && (e.before.input!=2 || e.before.route))) return false;
        if (wait.cursor)
            return r.quietBaseline() && e.previousReceiver==analogIdleRX && idleReceiver(e.before) && e.admissibleRoute();
        return !e.previousReceiver && !r.initialRaw && !r.initialRecords && e.before.safe();
    }
    sense::Report frontend{};
    dma::EventBatch<slots> timing{};
    uint32_t readyStatus=0,releasedStatus=0;
    unsigned load() const { return frontend.edge.profile.loadMask; }
    bool terminationOK() const {
        if (!load()) return !readyStatus && !releasedStatus;
        return record::inputMatches(readyStatus,load()) &&
            record::inputMatches(latchedStatus,load()) &&
            record::inputMatches(frontend.edge.control.status,load()) &&
            record::inputMatches(releasedStatus,0);
    }
    uint32_t armUS=0,doneUS=0,serialAtArm=0,latchedStatus=0,latchProof=0;
    // Nonzero only on the separate, disconnected Live REF diagnostic.
    // No ordinary passive acquisition may change an offset while armed.
    uint32_t testBefore=0,testUS=0,biasUS=0;
    uint64_t testCursor=0;
    uint32_t secondTestUS=0,secondBiasUS=0;
    uint64_t secondCursor=0,stepCount=0;
    bool incompleteTest=false;
    bool liveReference=false,heldReference=false,cancelled=false,priorPairStamp=false;
    bool priorPinPairStamp=false;
    record::LiveDepth liveDepth{};
    bool traverse=false,parked=false,reused=false;
    uint64_t armedAt=0;
    uint32_t readyDelay=0;
    ListenerLatch latch{};
    bool inlineRelease=false;
    bool readyListener() const {
        const auto &e=frontend.edge;
        return slots<=2 && heldReference && parked && longLive() && e.io.backplane() &&
            pxieLiveBusRole(e.io.code)==PXIeLiveBusListener && (e.control.seen&(1u<<5));
    }
    bool relatchEligible() const {
        // No remote ticket exists for a local edge. Any held Live receiver
        // without internal stimulus qualifies, with one record or two.
        if (pxieLiveBusRole(frontend.edge.io.code)==PXIeLiveBusListener) return readyListener();
        return slots<=2 && heldReference && parked && longLive() && !traverse && !incompleteTest && !tested();
    }
    ListenerLatch::Rules latchRules() const {
        return {slots,spacingUS()!=0,true,!pxieLiveBusRole(frontend.edge.io.code)};
    }
    // State 13 follows the first record of a pair while the selected time
    // since its REF runs. The comparator is blocked. This is neither ready,
    // progress nor an end. Internal steps lie further apart and never see it.
    unsigned spacingUS() const {
        return slots==2 && heldReference && parked && longLive() ? wait.holdoff.us():0u;
    }
    uint32_t quietStates(uint64_t records) const {
        return 0x68u | (spacingUS() && records ? 1u<<holdoffState:0u);
    }
    bool longLive() const {return liveDepth.supports(slots) && liveReference && wait.window==2;}
    // A deep record at a divided rate. Its pretrigger half fills before the
    // trigger window opens, and its tail can outlast that window by minutes.
    bool paced() const {return slots==1 && heldReference && liveDepth.paced();}
    bool fitsElapsed() const {
        if (!liveDepth.enabled()) return wait.fitsElapsed(slots,doneUS);
        // The old Buffer aperture takes 2.1 ms and is too long for a
        // short record. Check the programmed lead and trail for each
        // segment before granting timestamp credit. Check again from
        // the exact hardware START and REF values after the transfer.
        const auto aperture=liveDepth.lead()+liveDepth.trail();
        const auto spacing=wait.holdoff.ticks()>aperture ? wait.holdoff.ticks():aperture;
        return liveReference && liveDepth.supports(slots) &&
            uint64_t(doneUS)*157+512>=aperture+uint64_t(slots-1)*spacing;
    }
    bool idleStop() const {
        const auto &r=frontend.edge.control;
        // STOP may also end the fill or the tail of a paced record. The
        // last observed state is then the highest one seen.
        if (paced() && cancelled) return (r.state==3 || r.state==5 || r.state==6) &&
            !(r.seen&~0x68u) && !(r.seen>>(r.state+1));
        return r.state==5 && !(r.seen&~((longLive() && slots==2 && r.records==1)?quietStates(1):0x28u));
    }
    unsigned deadline() const {
        // Stop a quiet receiver before releasing the driven line. A
        // high-impedance transition can itself look like a rising edge.
        if (heldReference && pxieLiveBusRole(frontend.edge.io.code)==PXIeLiveBusListener)
            return PXIeLiveRefHoldUS-PXIeLiveBusReserveUS;
        if (paced()) return liveDepth.windowUS();
        // Reserve enough of the original four seconds for an in-flight tail
        // and for a holdoff that began just before the end.
        return heldReference ? PXIeLiveRefHoldUS-reservedTailUS()-spacingUS():wait.deadline();
    }
    unsigned reservedTailUS() const {
        return liveDepth.divider>1 || liveDepth.resident ? liveDepth.tailUS():0u;
    }
    unsigned grace() const {
        if (paced()) return 20000u+liveDepth.tailUS()+liveDepth.driftUS();
        return heldReference ? 20000u+reservedTailUS()+spacingUS():10000u;
    }
    unsigned period(unsigned elapsedPolls=PXIeLiveRefQuickPolls) const {
        if (heldReference && parked)
            return elapsedPolls<PXIeLiveRefQuickPolls ? unsigned(PXIeLiveRefQuickUS):
                paced() ? unsigned(PXIeDeepPollUS):unsigned(PXIeLiveRefSteadyUS);
        return heldReference ? unsigned(PXIeLiveRefPeriodUS):wait.period();
    }
    uint32_t minimumWait(unsigned pauses) const {
        const unsigned quick=pauses<PXIeLiveRefQuickPolls?pauses:unsigned(PXIeLiveRefQuickPolls);
        return quick*period(0)+(pauses-quick)*period();
    }
    unsigned pollsAllowed() const {
        // Slower polls keep the same total. The rest follow a long tail.
        return heldReference ? PXIeLiveRefHoldUS/(paced() ? unsigned(PXIeLiveRefSteadyUS):period())+2u+
            (parked?unsigned(PXIeLiveRefQuickPolls):0u):limitPolls+(longLive()?1u:0u);
    }
    uint64_t cursorBound() const {
        return heldReference ? uint64_t(PXIeLiveRefStrideLimit)*PXIeCrossStride:wait.cursorBound();
    }
    bool tested() const {return testBefore!=0;}
    // Only the disconnected single-record path can move both the
    // reference DAC and the optional DC target before hardware ARM.
    bool settledBeforeArm() const {
        const auto band=pxieLiveIOBand(frontend.edge.io.code);
        return slots==1 && parked && longLive() && tested() && !heldReference &&
               !traverse && (band==175 || band==300);
    }
    unsigned serialWritesInArm() const {
        return steps()*(parked && !settledBeforeArm() ? 14u:7u);
    }
    bool bandSweep() const {
        const auto code=frontend.edge.io.code;
        return slots==1 && liveReference && traverse && !parked && !heldReference &&
            !liveDepth.enabled() && !wait.window && !origin.code &&
            (code==pxieLiveIOWithBand(0,175) || code==pxieLiveIOWithBand(0,300));
    }
    unsigned steps() const {return tested() ? (incompleteTest ? 1:slots):0;}
    // The second slot starts during the first return-to-centre settle.
    // Its cumulative progress spans TWO 30 ms DAC settles, exceeding the
    // single-test 512 MiB guard in 53.69 ms. Bound it by the measured
    // interval since issuing the first step. No seek uses this counter.
    bool secondProgress(uint64_t elapsed) const {
        return slots==2 && parked && steps()==2 && testUS && stepCount==1 &&
            elapsed>testUS && elapsed-testUS<85000 && secondCursor>=64 && !(secondCursor%8) &&
            secondCursor<=((elapsed-testUS)*157u+512u)*64u;
    }
    bool serialProof() const {
        const auto &e=frontend.edge;
        if (incompleteTest && (slots!=2 || !parked || !tested() || !expired)) return false;
        if (steps()!=2 && (secondTestUS || secondCursor || secondBiasUS)) return false;
        if (parked) {
            if (!longLive() || traverse || (tested()==heldReference) ||
                e.profile.key()!=pxieLiveIOPreset(e.io.code) || e.profile.acMask || load() || e.channel>1 ||
                (reused && !e.control.handoff.fromRef)) return false;
            // Entry has three normal selectors, two conditioners with
            // latches, one comparator selector, three routes and two DACs.
            unsigned commands=0,writes=0,us=0;
            if (!reused) {
                commands=13;
                us=21500;
                for (unsigned i=0;i<2;++i) {
                    bool bias=e.profile.bias[i][center]!=mid,cap=e.profile.cap[i]!=0;
                    commands+=bias+cap;
                    us+=pxieTomicHeldWait(1000,0,0,i,(bias?30000u:0u)+(cap?10000u:0u),0);
                }
                writes=2*commands+5;
                if (e.io.plan.bnc) {commands+=4; writes+=9; us+=40650;}
                if (e.io.plan.digital) {commands-=6; writes-=15; us-=1000;}
            }
            if (tested()) {
                if (biasUS<30000 || biasUS>40000 ||
                    (settledBeforeArm() ? (!testUS || testUS>=9000 || e.control.polls<3) :
                                         (testUS<=biasUS || testUS>=50000)) ||
                    testUS+30000>doneUS || testCursor<64 || testCursor%8 ||
                    testCursor>=counterLimit || testBefore!=e.profile.bias[e.channel][e.rising?down:up] ||
                    e.selection!=pxieInputSetpoint(1000,e.rising?-16:16,e.channel,e.rising,PXIeStampAPI))
                    return false;
                if (steps()==2 && (secondBiasUS<30000 || secondBiasUS>40000 ||
                    secondTestUS<=testUS+30000+secondBiasUS || secondTestUS>=135000 ||
                    secondTestUS+30000>doneUS || !secondProgress(secondTestUS))) return false;
                commands+=6*steps(); writes+=14*steps(); us+=60000*steps();
                if (e.io.plan.dcSlot) {
                    if (steps()!=1 || !e.io.dcSet || !e.io.dcReturned || slots!=1) return false;
                    const auto count=e.io.dcMoves();
                    commands+=3*count; writes+=7*count; us+=30000*count;
                }
            } else if (testUS || testCursor || biasUS) return false;
            return e.commands==commands && e.serialWrites==writes && e.waitUS==us &&
                serialAtArm+serialWritesInArm()+7*(e.io.dcMoves()/2)==writes;
        }
        if (reused || (traverse && !tested())) return false;
        if (!tested()) return !testUS && !testCursor &&
            serialAtArm==e.commands+10+pxieTomicLoadCount(e.profile.loadMask) && frontend.accounting();
        if (slots!=1 || e.profile.key()!=(bandSweep() ? pxieLiveIOPreset(e.io.code):1000u) ||
            load() || e.profile.acMask || e.channel>1 ||
            testBefore!=e.profile.bias[e.channel][e.rising?down:up] ||
            testBefore==e.profile.bias[e.channel][center] || testCursor<64 || testCursor%8 ||
            testCursor>=counterLimit || !testUS || testUS+30000>doneUS ||
            (!traverse && e.selection!=pxieInputSetpoint(1000,e.rising?-16:16,e.channel,e.rising,PXIeStampAPI)) ||
            (traverse && (!liveReference || frontend.choice.levelUV< -60000 || frontend.choice.levelUV>60000)) ||
            e.commands<15+(traverse?3u:0u) || e.serialWrites<36+(traverse?7u:0u) ||
            e.waitUS<62000+(traverse?30000u:0u) || serialAtArm+(traverse?3u:0u)!=e.commands+11)
            return false;
        const unsigned count=e.commands-15-(traverse?3u:0u);
        return e.profile.fixedAccounting(count+4,e.serialWrites-36-(traverse?7u:0u),count,
                                         e.waitUS-62000-(traverse?30000u:0u));
    }
    Status status=Status::fresh;
    bool expired=false,busClosed=false;
    bool restored() const {
        const auto &e=frontend.edge;
        const auto &r=e.control;
        const auto &d=timing;
        const auto &b=d.bus;
        PXIeSenseChoice x{};
        PXIeTomicPreset cfg{};
        PXIeTomicPosition pos{};
        return pxieInputFromSweep(e.selection,e.profile.key(),PXIeStampAPI,&x,&pos,&cfg) &&
            frontend.settingsMatch() && terminationOK() && latch.valid(relatchEligible(),r.records,latchRules()) &&
            latchProof==pxieTomicSweepProof(e.profile.key(),PXIeStampAPI,e.profile.acMask,e.profile.loadMask) &&
            serialProof() &&
            x.input==e.channel && x.rising==e.rising && frontend.choice.input==x.input &&
            frontend.choice.rising==x.rising && frontend.choice.levelUV==x.levelUV &&
            r.attempted && r.finished && r.error==Error::none && r.state && baseline() &&
            r.ratio==(liveDepth.divider | (liveDepth.divider>1 ? 0x02000000u:0u)) &&
            r.clockSteps==(liveDepth.divider>1 ? 31u:0u) &&
            e.stage==10 && e.returned && e.source && e.clock && e.route && !e.taken &&
            (parked || (serialAtArm && serialAtArm<65536 && serialAtArm<e.serialWrites)) &&
            r.pulses()==0 && !r.emitted && r.routeTrace==15 && r.sources==4 &&
            r.stoppedMask==link::all && r.afterMask==link::all && r.finalState==1 &&
            !e.active.output && !e.after.output && e.after.route==e.before.route &&
            (e.active.route==analogMux || e.fixedRoute()) &&
            e.io.proof() && (!e.io.code || ((parked || bandSweep()) && e.fixedRoute())) &&
            e.clockBefore==e.io.baseClock && e.clockActive==e.io.clock() && e.clockAfter==e.clockBefore &&
            r.polls>0 && r.polls<=pollsAllowed() && doneUS>0 && doneUS>=armUS && doneUS<=r.elapsed &&
            (!heldReference || (longLive() && !tested())) && (!cancelled || (heldReference && expired &&
             idleStop() && doneUS<deadline()+(paced() && r.state==6 ? grace():0u))) &&
            armUS<deadlineUS && doneUS-armUS>=minimumWait(r.polls-1) && latchedStatus && !(latchedStatus&0x100) &&
            !d.drainError && !d.primed && d.resetPolls && (d.flags&dma::Stamp::resetOK)!=0 &&
            (d.flags&dma::Stamp::restored)!=0 && link::stampIdle(d.streamEnd) &&
            d.oldMemory==0xd3 && d.finalMemory==d.oldMemory && d.route.verified() &&
            d.deferredBaseline(d.preArmCount) &&
            d.deferred && d.baselineChecks==2 && !d.preArmCredit && d.previousReference==wait.previous &&
            d.liveHandoff==r.handoff.active() && d.livePairStamp==priorPairStamp &&
            d.livePinPairStamp==priorPinPairStamp &&
            d.repeatedAnalog==bool(wait.previous) && !d.repeatedLocal &&
            b.finished && !(b.flags&link::retained) && (b.flags&link::restored)!=0 &&
            b.isolated==link::all && b.prepared==3 && b.completed==3;
    }
    // Zero records alone is insufficient. An observed post-trigger state,
    // dirty route, unexpected status or partial transfer ends the series.
    bool renewable() const {
        const auto &e=frontend.edge;
        const auto &r=e.control;
        return !wait.series && wait.number && wait.number<PXIeInputArmLimit && status==Status::expired && noTransfer() &&
            !r.records && !r.afterRecords && r.afterRaw && r.state==5 && !(r.seen&~0x28u) &&
            record::inputMatches(latchedStatus,load()) && r.status==latchedStatus && !e.before.route &&
            (wait.cursor || e.before.input==2) && idleReceiver(e.after);
    }
    // A complete set or a certified clean timeout. No local pointers or driver addresses
    // are part of the stream, even for the offline model.
    bool encode(uint64_t *v,uint64_t entry) const {
        if (!v || !entry || !origin.valid() || tested() || liveReference || frontend.edge.control.handoff.fromRef) return false;
        const bool timeout=status==Status::expired && noTransfer();
        if (!timeout && (status!=Status::recorded || !received())) return false;
        static_assert(PXIeStampScalars==16 && words==16+3*PXIeStampScalars);
        const auto &e=frontend.edge;
        const auto &r=e.control;
        const auto &p=e.profile;
        const unsigned again=timeout && renewable() ? unsigned(PXIeInputRenewable):0u;
        v[0]=pair(PXIeStampAPI,markerFor(timeout ? expiryMarker:successMarker)|again);
        v[1]=entry;
        v[2]=pair(e.selection,p.key());
        v[3]=pair(packed(p.bias[0][center],p.bias[1][center]),packed(p.low[e.channel],p.high[e.channel]));
        v[4]=pair(e.serialWrites,e.waitUS);
        v[5]=pair(r.flags,latchedStatus|(releasedStatus<<16));
        v[6]=pair(armUS,doneUS);
        v[7]=pair(e.commands,r.elapsed);
        v[8]=pair(serialAtArm|(latchProof<<16),wait.pollWord(r.polls));
        if (timeout) {
            v[9]=pair(uint32_t(r.raw),uint32_t(r.afterRaw));
            v[10]=pair(uint32_t(r.records),uint32_t(r.afterRecords));
            v[11]=pair(r.state,r.finalState);
            v[12]=pair(r.status,r.seen);
            v[13]=pair(timing.flags,timing.bus.flags);
            v[14]=pair(timing.zeroCreditChecks,timing.resetPolls);
            v[15]=pair(timing.streamEnd,uint32_t(timing.preArmCount));
            for (unsigned i=16;i<wordCount;++i) v[i]=0;
            return true;
        }
        v[9]=pair(r.first,r.seen);
        v[10]=pair(r.state,r.finalState);
        v[11]=pair(uint32_t(r.records),uint32_t(r.afterRecords));
        v[12]=pair(r.reads,r.writes);
        v[13]=pair(e.before.input,e.after.input);
        v[14]=pair(e.active.input,e.active.route);
        v[15]=pair(e.clockBefore,e.clockActive);
        timing.meta(v+16);
        timing.details(v+32);
        timing.trace(v+48);
        if (wait.previous) {
            // The one software padding word follows all 5*N event cells.
            // Zero retained records or log2(N)+1, preserving the pair format.
            constexpr unsigned padding=48+5*slots;
            constexpr uint64_t retained=slots==1 ? 1:slots==2 ? 2:slots==4 ? 3:slots==8 ? 4:5;
            if (timing.changed!=5*slots || v[padding] || (r.initialRecords && r.initialRecords!=slots)) return false;
            v[padding]=wait.previous | (r.initialRecords ? retained<<61:0);
        }
        return true;
    }
    bool noTransfer() const {
        const auto &r=frontend.edge.control;
        const auto &d=timing;
        const auto &b=d.bus;
        return expired && restored() && latchedStatus<=65535 && r.status && r.status<=65535 &&
            (r.seen&~quietStates(r.records))==0 && (r.state<32 && r.seen&(1u<<r.state)) &&
            (cancelled || busClosed || doneUS>=deadline()) && doneUS<deadline()+grace() &&
            (!busClosed || (!cancelled && heldReference && parked && longLive() && idleStop() &&
                pxieLiveBusRole(frontend.edge.io.code)==PXIeLiveBusSource &&
                doneUS>=PXIeLiveBusMinimumUS && doneUS<deadline())) &&
            r.flags==sense::quietFlags && (r.state==3 || r.state==5 || r.state==6) &&
            r.records<slots && r.afterRecords==r.records && r.raw>=64 && r.raw<cursorBound() && r.raw%8==0 &&
            (r.afterRaw==0 || (r.afterRaw>=r.raw && r.afterRaw<cursorBound() && r.afterRaw%8==0)) &&
            !(r.status&0x100) && d.zeroCreditChecks==3 && !d.controllerHeld &&
            d.flags==(dma::Stamp::setup|dma::Stamp::resetOK|dma::Stamp::restored) &&
            !d.hostEndUS && d.hostBeginUS &&
            b.fault==link::Fault::prerequisite && b.failedAt==link::Phase::configure &&
            b.flags==(link::restored|link::intact) && !b.masterUS && b.count==UINT64_MAX &&
            !d.observed && !d.changed && !d.tags;
    }
    bool received() const {
        const auto &e=frontend.edge;
        const auto &r=e.control;
        const auto &d=timing;
        const bool digital=e.io.coarse();
        if (expired || !restored() || r.flags!=record::success || !r.template slotReady<slots>(load()) ||
            r.state!=10 || r.raw || r.records!=slots || !record::inputMatches(r.status,load()) || latchedStatus!=r.status ||
            !d.controllerHeld || d.statusAtCompletion!=latchedStatus ||
            !(digital ? (heldReference && parked && d.pinsReady()):d.recordReady()) ||
            d.hostEndUS<=d.hostBeginUS || d.zeroCreditChecks!=4 || d.observed!=(digital?32u:40u)*slots ||
            d.left!=(digital?8u*(slots+1):8u) || d.tags!=(digital?0x9cu:0xbcu) ||
            doneUS>=deadline()+(longLive()?grace():0u) ||
            !fitsElapsed()) return false;
        if constexpr (slots==2) {
            if (!origin.code && !wait.holdoff.code && !wait.series && !wait.window) {
                fast::Pair p;
                if (!p.parse(d.events,d.changed,e.bounds)) return false;
                const auto &a=p.record[0],&b=p.record[1];
                return b.start>a.reference && b.start-a.reference>=PXIeCrossPostTicks &&
                    b.reference>a.start && b.reference-a.start+PXIeCrossPostTicks<=uint64_t(doneUS)*200+512;
            }
        }
        fast::Segmented<slots,true> index;
        // A full 16-record train nearly fills the 40 ms wait. Use the
        // nominal 156.25 ticks/us rounded up, plus the existing latch
        // tolerance. Older record formats retain their historical bound.
        const unsigned ticksPerUS=slots==16 || wait.window ? 157:200;
        if (liveReference) {
            if constexpr (slots<=2) {
                if (origin.code || !index.parseLive(d.events,d.changed,e.bounds,wait.window,nullptr,heldReference,liveDepth,digital)) return false;
            } else return false;
        } else if (!index.parse(d.events,d.changed,e.bounds,origin,nullptr,wait.window)) return false;
        const uint64_t trail=liveDepth.enabled()?liveDepth.trail():origin.trail();
        if (index.at(slots-1)->reference-index.at(0)->start+trail>uint64_t(doneUS)*ticksPerUS+512) return false;
        if (wait.previous && (index.at(0)->start<=wait.previous ||
            index.at(0)->start-wait.previous<PXIeCrossPostTicks ||
            index.at(0)->start-wait.previous<origin.trail())) return false;
        for (unsigned i=1;i<slots;++i)
            if (index.at(i)->reference-index.at(i-1)->reference<wait.holdoff.ticks()) return false;
        return true;
    }
};
using Outcome=SlotOutcome<2>;
static_assert(Outcome::wordCount==words);

// A quiet shared listener stops first. Only the caller that validated its
// ready ticket supplies a watch. In the final part of a long wait, check
// the host's release word between sleeps. This can advance the next real
// hardware latch, never report a stop or authorize a transfer on its own.
struct ListenerStopWatch {
    const PXIeLiveRefControl *control=nullptr;
    uint32_t ordinal=0,peer=0;
    uint64_t readyUS=0;

    template<class Timer> bool pause(Timer &timer,uint32_t period,uint64_t armedAt,uint32_t floor) const {
        constexpr uint32_t end=PXIeLiveRefHoldUS-PXIeLiveBusReserveUS;
        // The receiver's ready timestamp follows its arm. Allow 40 ms
        // before the expected release for this offset and poll jitter.
        constexpr uint32_t lead=40000, slice=1000;
        static_assert(PXIeLiveRefSteadyUS==5*slice && end>lead);
        const auto begin=timer.nowUS();
        // Retain the original lower bound for *all* poll counts, including
        // an early wake followed by a late edge or a cancelled wait.
        if (!control || !ordinal || !peer || !readyUS || period!=PXIeLiveRefSteadyUS ||
            begin<armedAt || begin-armedAt<floor || begin<readyUS || begin-readyUS<end-lead ||
            begin-readyUS>=PXIeLiveRefHoldUS) {
            timer.delayUS(period);
            const auto now=timer.nowUS();
            return now>=begin && now-begin>=period;
        }
        auto last=begin;
        for (unsigned i=0;i<5;++i) {
            if (PXIeLiveBusClosed(control)==ordinal && PXIeLiveBusPermit(control)==ordinal &&
                PXIeLiveBusPeerTime(control)==readyUS && PXIeLiveBusPeerOrdinal(control)==peer) return true;
            timer.delayUS(slice);
            const auto now=timer.nowUS();
            if (now<last || now-last<slice) return false;
            if (now-begin>=period) return true;
            last=now;
        }
        return false;
    }
};

// Only the held Live reference can interrupt a paced record. No other
// receiver may arm one.
template<class Reference,class=void> struct Interrupts {static constexpr bool value=false;};
template<class Reference> struct Interrupts<Reference,decltype(void(Reference::interrupts))> {
    static constexpr bool value=Reference::interrupts;
};

// The default receiver cannot export a trigger. Only the paired
// dispatcher can instantiate a route with a second endpoint.
struct LocalInput {
    template<class T> bool acquire(T &t) { return t.observe(); }
    template<class T> bool sample(T &) { return true; }
    static constexpr bool paired=false;
};
template<class PCI,class Timer,class Reference=LocalInput,unsigned slots=2>
struct Transfer final: dma::EventBatch<slots> {
    static_assert(slots==2 || slots==4 || slots==8 || slots==16 || !Reference::paired);
    using Base=dma::EventBatch<slots>;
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
    Reference reference{};
    sense::HeldFront *front=nullptr;
    using Receiver=Detect<PCI,Timer,record::Layout::shared,slots>;
    Receiver b;
    SlotOutcome<slots> &out;
    bool entered=false,cleaned=false,safeExit=false;
    // Latest time at which the current paced record had no trigger yet.
    uint64_t quietAt=0;
    uint32_t prepareExtraUS() const {
        return out.paced() ? out.deadline()+out.grace()-PXIeLiveRefHoldUS:0u;
    }
    // STOP during a tail abandons the record. Within the last moments let
    // it finish, so the stop never races the hardware's own completion.
    bool stoppable(uint64_t now) const {
        return b.r.state==3 || b.r.state==5 || (b.r.state==6 && quietAt &&
            now+20000u+out.liveDepth.driftUS()<quietAt+out.liveDepth.tailUS());
    }
    // Sleep in short slices without touching the card. Return early when
    // the host asks for STOP or disappears. The next poll decides.
    bool rest(uint64_t until,uint32_t state,uint64_t since) {
        auto &c=b.c;
        for (;;) {
            const auto now=c.timer.nowUS();
            c.liveWaitUS=uint32_t(now-b.epoch);
            if (!c.available()) return false;
            if (now>=until) return true;
            const auto left=until-now;
            c.timer.delayUS(left<PXIeDeepSliceUS ? uint32_t(left):unsigned(PXIeDeepSliceUS));
            if constexpr (Interrupts<Reference>::value) {
                if (reference.interrupted(c.timer.nowUS(),state,since-out.armedAt,out.armedAt)) return true;
            }
        }
    }
    Transfer(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,SlotOutcome<slots> &o):
        b(pci,bar,timer,o.frontend.edge,online),out(o) { deferred=true; }

    bool observe(ListenerStopWatch watch={}) {
        auto &c=b.c;
        auto &r=b.r;
        auto &timer=c.timer;
        b.e.stage=3;
        b.epoch=timer.nowUS();
        if (!c.arm()) return false;
        const auto armedAt=timer.nowUS()-b.epoch;
        if (armedAt>=deadlineUS) return r.fail(Error::timeout);
        out.armUS=uint32_t(armedAt);
        out.armedAt=b.epoch+armedAt;
        out.serialAtArm=b.serial.writes;
        const auto deadline=out.deadline();
        b.e.stage=4;
        // A snapshot taken while the ring is still filling can miss
        // readiness by a whole poll. A 6.4 ns tick is 4/625 us. Wait at
        // most 53 us per divider for short REF or one selected part of the
        // ring for deep Buffer. Keep the original ARM clock and stop budget.
        const bool paced=out.paced();
        if (paced && !Interrupts<Reference>::value) return r.fail(Error::context);
        if (out.liveDepth.enabled()) {
            const unsigned fill=out.liveDepth.fillUS();
            if (!out.liveReference || !fill || (out.liveDepth.resident ?
                (!out.heldReference || !out.parked || slots!=1 || !out.liveDepth.valid() || (!paced && fill>214747u)):
                fill>53u*out.liveDepth.divider)) return r.fail(Error::context);
            if (paced) {
                c.liveWaitLimitUS=deadline+out.grace();
                if (!rest(out.armedAt+fill,3,out.armedAt)) return false;
                quietAt=timer.nowUS();
            } else timer.delayUS(fill);
        }
        auto latch=[&]() {
            return b.serial.command(2) && c.put(0x20184,0x28) && c.get(0x201a0,r.state) &&
                (r.state==10 || c.put(0x20184,8));
        };
        bool extending=false,resting=false;
        const unsigned spacing=out.spacingUS();
        uint64_t blockedAt=0;
        for (unsigned i=0;i<out.pollsAllowed();++i) {
            const auto polled=timer.nowUS();
            if (!latch()) return false;
            if (!out.latch.resolve(r.state,out.relatchEligible(),b.epoch,
                    deadline+out.grace(),timer,latch,out.latchRules()))
                return r.fail(Error::state);
            if (r.state==holdoffState) {
                // The holdoff began at REF, before the first look at it. Two
                // looks are therefore less than one holdoff apart.
                if (!blockedAt) blockedAt=timer.nowUS();
                if (!spacing || polled>=blockedAt+spacing+100u) return r.fail(Error::state);
            } else if (r.state!=3 && r.state!=5 && r.state!=6 && r.state!=10) return r.fail(Error::state);
            if (!r.polls++) r.first=r.state;
            r.seen|=1u<<r.state;
            r.observe();
            if (!out.readyDelay && r.state!=3)
                out.readyDelay=uint32_t(timer.nowUS()-out.armedAt);
            if (paced && (r.state==3 || r.state==5)) quietAt=polled;
            if (!reference.sample(*this)) return r.fail(Error::mode);
            const auto elapsed=timer.nowUS()-b.epoch;
            if (elapsed>=deadline+out.grace()) return r.fail(Error::timeout);
            out.doneUS=uint32_t(elapsed);
            if (out.heldReference) {
                c.liveWaitUS=out.doneUS;
                // A tail that began inside the window may still be stopped.
                if (elapsed>=deadline && !(paced && r.state==6)) out.cancelled=false;
            }
            // One extra poll for the tail of an already triggered record.
            // A partial event can never be reported as a quiet window. A
            // holdoff is waited out too: STOP is only proven from state 5.
            const bool extended=out.liveDepth.divider>1 || out.liveDepth.resident || spacing;
            const bool tail=out.longLive() && (!extending || extended) && (r.state==6 || r.state==holdoffState) &&
                elapsed>=deadline && (paced || elapsed<deadline+(extended ? out.grace()-10000u:out.grace()/2));
            if (tail) extending=true;
            if (r.state==10 || out.cancelled || out.busClosed || (elapsed>=deadline && !tail)) {
                if (!c.counts(r.raw,r.records) || !c.get(0x201f8,r.status)) return false;
                if (!out.latch.valid(out.relatchEligible(),r.records,out.latchRules())) return r.fail(Error::count);
                out.latchedStatus=r.status;
                if ((r.status&0x100) || (out.load() && !record::inputMatches(r.status,out.load())) ||
                    b.serial.writes!=out.serialAtArm+out.serialWritesInArm()) return r.fail(Error::status);
                if (r.state==10) {
                    if (out.incompleteTest || (elapsed>=deadline && !out.longLive()) || !out.fitsElapsed() ||
                        !record::inputMatches(r.status,out.load()) || r.records!=slots || r.raw)
                        return r.fail(Error::count);
                    r.flags|=record::complete;
                    b.e.stage=5;
                    return true;
                }
                if (r.records>=slots || r.raw>=out.cursorBound() || r.raw%8) return r.fail(Error::count);
                out.expired=true;
                return false;
            }
            // The end of the tail is known to within one poll. Sleep until
            // then, so a long tail costs no polls and stays interruptible.
            if (paced && r.state==6 && !resting) {
                resting=true;
                if (!rest(quietAt+out.liveDepth.tailUS(),6,quietAt)) return false;
            }
            if (!watch.pause(timer,out.period(i),out.armedAt,out.minimumWait(i+1))) return r.fail(Error::timeout);
        }
        return r.fail(Error::timeout);
    }
    template<class IO> bool configure(IO &io) {
        auto &r=b.r;
        if (entered || !r.attempted || r.finished || !io.command(2) || !inspect(io)) return false;
        entered=true;
        if (!out.liveDepth.valid() || (out.liveDepth.enabled() && (!out.liveReference || !out.liveDepth.supports(slots) ||
            Reference::paired || out.origin.code || out.wait.number || out.wait.series ||
            (out.wait.holdoff.code && (slots!=2 || !out.parked || !out.longLive())))))
            return r.fail(Error::context);
        if (!out.origin.valid() || !out.wait.valid(slots) || (Reference::paired && (!out.origin.joint() || !out.wait.shared())) ||
            !sense::prepare(b,out.origin,out.wait.holdoff,out.wait.series,out.wait.window,front,out.liveDepth) ||
            r.oldEvent!=eventOld || r.oldControl!=timingOld) return false;
        // Check the analog receiver before preparing the stream and before
        // a paired source can enable the backplane line.
        if ((Reference::paired || !b.e.active.route) && !b.e.fixedSelection()) return r.fail(Error::mode);
        if (!io.command(2) || !prepareStream(io) || !queueEarly(io)) return false;
        if (out.load() && (!b.c.get(0x201f8,out.readyStatus) ||
                           !record::inputMatches(out.readyStatus,out.load()))) return r.fail(Error::status);
        hostBeginUS=io.timer.nowUS();
        if (!reference.acquire(*this)) return false;
        if (!(r.flags&record::complete) || !b.c.pending || !confirmComplete(io) ||
            !record::inputMatches(statusAtCompletion,out.load()) || !b.serial.identity(b.e.io.clock())) return r.fail(Error::count);
        return true;
    }
    template<class IO> bool transfer(IO &io) {
        if constexpr (Reference::paired) reference.masterOn=io.masterStart;
        if (out.expired || !entered || !controllerHeld || zeroCreditChecks!=4 || baselineChecks!=2 ||
            preArmCredit || !b.c.pending || !(b.r.flags&record::complete) || b.r.flags&record::stopped ||
            !io.command(6) || !grant(io) || !collect(io)) return false;
        hostEndUS=io.timer.nowUS();
        return true;
    }
    template<class IO> bool restore(IO &io) {
        auto &c=b.c;
        auto &r=b.r;
        if (!io.command(2) || !io.backend.online() || c.lost || bus.fault==link::Fault::disconnect) return false;
        if constexpr (Reference::paired) {
            if (bus.flags&link::disabled) reference.masterOff=io.timer.nowUS();
        }
        if (entered && !cleaned) {
            cleaned=true;
            if (controllerHeld && c.finishCapture(out.load())) b.e.stage=9;
            if (out.expired && c.pending && !(r.flags&record::complete) && c.stop(r.finalState,false)) {
                r.flags|=record::stopped;
                if (c.get(0x201f8,r.status) && c.counts(r.afterRaw,r.afterRecords) &&
                    !(r.status&0x100) && (!out.load() || record::inputMatches(r.status,out.load())) &&
                    r.records==r.afterRecords) b.e.stage=9;
                else r.fail(Error::count);
            }
            if (!c.lost && io.command(2)) {
                if (b.e.io.dcSet && b.e.stage==9 && (r.flags&record::stopped) &&
                    !b.e.io.parkDC(b.serial,b.e.profile,b.e.channel,true)) r.fail(Error::cleanup);
                if (out.traverse && out.testUS && b.e.stage==9 && (r.flags&record::stopped) &&
                    !b.serial.input(b.e.channel,b.e.profile.bias[b.e.channel][center],latch,2))
                    r.fail(Error::cleanup);
                const bool park=front && r.error==Error::none && b.e.stage==9 &&
                    ((controllerHeld && (r.flags&record::complete)) || out.expired);
                b.e.returned=b.restore(park);
                // On a rejected arm there may never be a held front to
                // release later. Record the independent unwind result.
                out.inlineRelease=front && !park && !front->active && b.e.returned &&
                    b.serial.returned && !b.serial.uncertain && b.e.io.pinsReleased() &&
                    !b.serial.touched && !b.serial.loadMask &&
                    b.serial.offsets[0]==mid && b.serial.offsets[1]==mid &&
                    !b.serial.capacitors[0] && !b.serial.capacitors[1] &&
                    idleReceiver(b.e.after) && b.e.clockAfter==b.e.io.baseClock &&
                    (r.flags&record::idle) && (r.flags&record::healthy);
                if (b.e.returned && park && !front->keep(b)) b.e.returned=false;
            }
            if (b.e.returned && out.load())
                b.e.returned=c.get(0x201f8,out.releasedStatus) && record::inputMatches(out.releasedStatus,0);
            if (!b.e.returned) r.fail(Error::cleanup);
        }
        if (c.lost || !io.backend.online()) return false;
        safeExit=Base::restore(io);
        return safeExit;
    }
    template<class Backend>
    void run(const calibration::Result *cal,const Sweep *sweep,uint64_t key,Backend &backend,bool automatic=false) {
        auto &r=b.r;
        auto &e=b.e;
        auto &c=b.c;
        if (out.status!=Status::fresh || !r.begin() || !begin()) return;
        out.status=Status::failed;
        if (front) {
            if (!out.longLive() || out.traverse || Reference::paired ||
                (front->active && !r.handoff.fromRef)) return;
            out.parked=true;
            out.reused=front->active;
        }
        if (!out.wait.valid(slots) || (Reference::paired && !out.wait.shared())) return;
        if (out.liveReference && (!out.liveDepth.supports(slots) || (slots==2 && !out.parked) ||
            Reference::paired || out.wait.series || out.wait.number ||
            out.wait.previous || out.wait.cursor || out.origin.code ||
            (out.wait.holdoff.code && (slots!=2 || !out.longLive() || !out.liveDepth.enabled())) ||
            (out.wait.window!=0 && out.wait.window!=2))) return;
        if (r.handoff.active()) {
            if (Reference::paired || r.handoff.fromBuffer || (r.handoff.fromRef && !out.liveReference) ||
                out.wait.previous || out.wait.cursor ||
                !r.handoff.matches(r.handoff.raw,r.handoff.records)) return;
            this->liveHandoff=true;
            this->livePairStamp=out.liveReference && out.priorPairStamp;
            this->livePinPairStamp=out.liveReference && out.priorPinPairStamp;
            r.rearmed=true;
            e.previousReceiver=analogIdleRX;
        } else if (out.wait.previous) {
            this->previousReference=out.wait.previous;
            this->repeatedAnalog=true;
            if constexpr (slots!=2) r.resumedInputDepth=slots;
            r.rearmed=true;
            e.previousReceiver=analogIdleRX;
        } else if (out.wait.cursor) {
            r.quietCursor=out.wait.cursor;
            r.rearmed=true;
            e.previousReceiver=analogIdleRX;
        }
        const bool valid=(!e.io.code || (!Reference::paired &&
            ((out.parked && out.longLive()) || out.bandSweep()))) &&
            c.online && __atomic_load_n(c.online,__ATOMIC_ACQUIRE) &&
            out.frontend.configure(cal,sweep,key,true,automatic && out.liveReference && out.heldReference) &&
            pxieTomicTDC(cal->image,sizeof cal->image,&e.bounds) &&
            e.bounds.minCode>=60 && e.bounds.maxCode<=200;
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
        if (out.noTransfer()) out.status=Status::expired;
        else if (out.received()) out.status=Status::recorded;
    }
};

// Hold the only reference to the reader until the timestamp transfer has
// returned its pages. Missing input is terminal for this attempt. No
// software retrigger, synthetic edge or implicit second ARM is available.
template<unsigned slots> class SlotSession {
    fast::SlotReader<slots> reader{};
    SlotOutcome<slots> result{};
    bool attempted=false,started=false;
public:
    bool chooseOrigin(record::Origin value,Wait wait={}) {
        if (attempted || !value.valid() || result.origin.code || !wait.valid(slots) || result.wait.number || result.wait.holdoff.code || result.wait.window) return false;
        result.wait=wait;
        result.origin=value;
        return true;
    }
    void afterLive(uint64_t stop) { result.frontend.edge.control.handoff={stop,0,false}; }
    const SlotOutcome<slots> &outcome() const { return result; }
    const FullEdge &report() const { return result.frontend.edge; }
    bool ready() const { return started && reader.active && reader.fault==fast::Fault::none; }
    bool complete() const { return started && reader.complete(); }
    fast::Fault fault() const { return reader.fault; }
    unsigned framesRead() const { return reader.accepted; }
    unsigned transfers() const { return reader.transfers; }
    template<class PCI,class Timer,class Backend,class Release>
    bool acquire(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,
                 const calibration::Result *cal,const Sweep *sweep,uint64_t key,
                 Backend &backend,Release release) {
        if (attempted) return false;
        attempted=true;
        Transfer<PCI,Timer,LocalInput,slots> run(pci,bar,timer,online,result);
        run.run(cal,sweep,key,backend);
        release(&backend,result.timing.bus);
        if (result.status!=Status::recorded || !result.received() || !run.b.c.available() ||
            !run.b.serial.command(0)) return false;
        if constexpr (slots==2) {
            if (!result.origin.code && !result.wait.holdoff.code && !result.wait.series && !result.wait.window) {
                started=reader.begin(result.timing.events,result.timing.changed,result.frontend.edge.bounds,result.timing.liveHandoff);
                return started;
            }
        }
        fast::Segmented<slots,true> index;
        started=index.parse(result.timing.events,result.timing.changed,result.frontend.edge.bounds,result.origin,nullptr,result.wait.window) &&
            reader.template beginSegments<true,true>(index,result.wait.previous);
        if (started && result.timing.liveHandoff) reader.rearmed=true;
        return started;
    }
    template<class Get>
    bool next(unsigned n,fast::Frame &out,Get get) {
        // A passive acquisition accepts arbitrary ADC content. Its proof
        // is the trigger record, address plan, repeated samples and anchors.
        return ready() && reader.next(n,out,get);
    }
};
using Session=SlotSession<2>;
using Batch=fast::PacketStream<Session,marker>;
template<unsigned slots>
using SlotBatch=fast::PacketStream<SlotSession<slots>,SlotOutcome<slots>::successMarker,slots>;
} // namespace topaz::analog::passive
