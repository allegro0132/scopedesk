#pragma once
#include "../Topaz/TopazAnalog.hpp"
#include "TomicStreamStep.hpp"
#include "TomicProbePulse.hpp"

namespace topaz::stream {

// This object is private to a single recording. Keep the serial-interface
// budget independent of the DMA blocks and of the time spent in the ring.
template<class PCI,class Timer> struct Front {
    using Control=record::Capture<PCI,Timer,true,true,record::Layout::shared,1000,true>;
    static_assert(PXIeStreamNormalADC==1 && PXIeStreamBias==0);
    record::Result r{};
    Control c;
    analog::Serial<Control> serial;
    analog::Profile profile{};
    StepStart gate{};
    uint32_t paired=0,channel=0;
    bool watching=false,rising=false;
    bool gateSource() const {return paired && PXIeDuoSource(paired);}
    // Both endpoints retain the checked input settings. Only A
    // computes and programs the trigger DACs. A has one separate,
    // explicitly selected internal test which returns both biases to center.
    unsigned pairMoves=0;
    bool internalStep() const {return gateSource() && PXIeDuoStepRole(paired);}
    bool prepareStep() {
        if (!internalStep() || !watching || !prepared || phase!=3 || pairMoves || tag ||
            profile.key()!=1000 || profile.loadMask || profile.acMask || channel>1 ||
            serial.writes!=atArm+15 || serial.uncertain || serial.touched!=3 ||
            !serial.identity() || !serial.is(0x20a10,0) || !serial.is(0x20a30,0) ||
            !serial.is(0x20a34,0)) return r.fail(record::Error::context);
        for (unsigned i=0;i<2;++i) {
            const auto dac=profile.bias[i][rising?analog::down:analog::up];
            if (serial.offsets[i]!=profile.bias[i][analog::center] ||
                !serial.input(i,dac,analog::latch,i==channel?2:1)) return r.fail(record::Error::state);
            ++pairMoves;
        }
        return serial.writes==atArm+29 && serial.identity();
    }
    // A must observe a still-waiting controller after moving the other input.
    // The selected input comes last. DMA cannot begin before both are centered.
    bool centerStep(unsigned n) {
        if (n>1 || !internalStep() || !prepared || phase!=3 || !watching ||
            pairMoves!=2+n || channel>1 || serial.writes!=atArm+29+7*n || serial.uncertain ||
            serial.touched!=3 || !serial.identity(analog::analogClock) ||
            !serial.is(0x20a30,0) || !serial.is(0x20a34,0)) return r.fail(record::Error::context);
        const unsigned i=n?channel:1-channel;
        if (serial.offsets[i]!=profile.bias[i][rising?analog::down:analog::up] ||
            !serial.input(i,profile.bias[i][analog::center],analog::latch,n?2:1))
            return r.fail(record::Error::state);
        ++pairMoves;
        return serial.writes==atArm+15+7*pairMoves &&
            (!n || (serial.offsets[0]==profile.bias[0][analog::center] &&
                    serial.offsets[1]==profile.bias[1][analog::center]));
    }
    bool resolveGate(const calibration::Result *table,uint32_t role) {
        PXIeTomicEdgeChoice x{};
        PXIeTomicPlan plan{};
        const auto stimulus=PXIeDuoStepRole(role);
        const unsigned key=stimulus ? stimulus:PXIeDuoGateChoice(role);
        if (paired || !ready() || !table || !table->ok() || gate.tag || !key ||
            profile.key()!=PXIeDuoGatePreset(role,PXIeStampAPI) || profile.loadMask!=(tag>>10) ||
            profile.acMask!=((tag>>8)&3u) || !PXIeDuoGatePositions(role,tag,PXIeStampAPI)) return false;
        const unsigned relative=PXIeDuoRelativeInput(key,profile.key(),PXIeStampAPI);
        if (relative) {
            x.input=key&1u;
            x.rising=!(key&2u);
        } else if (!pxieTomicEdgeChoice(key,&x) || x.input>1) return false;
        if (stimulus && (profile.key()!=1000 || tag || profile.acMask || profile.loadMask ||
            x.levelMV!=(x.rising ? -40:40))) return false;
        if (PXIeDuoSource(role)) {
            if (stimulus) for (unsigned i=0;i<2;++i) {
                const auto middle=profile.bias[i][analog::center];
                const auto before=profile.bias[i][x.rising?analog::down:analog::up];
                if (before<8192 || before>57344 ||
                    (x.rising ? before+500>middle:before<middle+500)) return false;
            }
            PXIeTomicPreset active{};
            if (!pxieTomicPreset(profile.member(x.input),PXIeStampAPI,&active) ||
                !(relative ? pxieInputPlanForPreset(table->image,sizeof table->image,relative|(tag<<16),profile.key(),&plan):
                  pxieTomicEdgePlanForRange(table->image,sizeof table->image,key,active.filterMHz,active.rangeMV,&plan)) ||
                plan.offsetDAC!=profile.bias[x.input][analog::center] || plan.lowDAC==plan.highDAC ||
                plan.lowDAC<1024 || plan.lowDAC>3072 || plan.highDAC<1024 || plan.highDAC>3072) return false;
            profile.low[x.input]=plan.lowDAC;
            profile.high[x.input]=plan.highDAC;
        }
        channel=x.input;
        rising=x.rising;
        paired=role;
        return true;
    }
    uint32_t tag=0,phase=0,atArm=0,checks=0,setupUS=0,releaseUS=0;
    uint32_t readyStatus=0,releasedStatus=0;
    uint32_t termination() const {return readyStatus|(releasedStatus<<16);}
    bool prepared=false,returned=false;
    bool probeRequested=false,passive=false;
    ProbePulse probe{};
    bool canProbe() const {
        return probeRequested && !paired && !gate.tag && !tag && !watching && !profile.loadMask &&
            !profile.acMask && ProbePulse::setting(profile.key(),probe.passive) && !serial.uncertain && !probe.stage;
    }
    bool probeBurst(uint64_t epoch) {
        if (!canProbe() || !prepared || phase!=3 || serial.touched!=3 || !atArm ||
            serial.writes!=atArm || serial.offsets[0]!=profile.bias[0][analog::center] ||
            serial.offsets[1]!=profile.bias[1][analog::center]) return false;
        record::Result pulseIO{};
        Control io{c.pci,c.bar,c.timer,pulseIO,c.online};
        const bool ok=probe.run(io,epoch);
        if (io.lost) c.lost=true;
        return ok && !io.lost && pulseIO.error==record::Error::none;
    }

    Front(PCI *device,uint8_t bar,Timer &timer,uint32_t *online):
        c{device,bar,timer,r,online},serial{c} {}
    uint32_t armEvidence() const {return atArm|(serial.latchProof()<<16);}
    uint32_t key() const {return (tag<<16)|profile.key();}
    // Validate the automatic Live profile for capture or independent PFI.
    // Never manufacture a sweep receipt or
    // program a test offset, termination, trigger or external stimulus.
    bool resolvePassive(const calibration::Result *table) {
        if (phase || !table || !table->ok() || tag || gate.tag || paired || probeRequested ||
            !profile.resolveSweep(*table,PXIeRollingFront) || profile.key()!=1000 ||
            profile.split() || profile.loadMask || profile.acMask || profile.filterMHz()!=20 ||
            !(profile.word(0)&(1ull<<24)) || !(profile.word(1)&(1ull<<24))) return false;
        passive=true;
        phase=1;
        return true;
    }
    // Explicit independent Live only. Preserve the centered DC preset.
    bool terminateLive(const calibration::Result *table,unsigned mask) {
        if (!table || !ready() || key()!=PXIeRollingFront || !mask || mask>3 ||
            gate.tag || paired || probeRequested || !profile.heldPosition(*table,(mask<<26)|profile.key())) return false;
        tag=mask<<10;
        return profile.loadMask==mask && !profile.acMask;
    }
    bool resolve(const calibration::Result *table,const analog::Sweep *prior,uint64_t requestedTag=0,uint64_t marker=0) {
        if (phase || !table || !prior || !prior->ok() || !table->ok() ||
            !profile.resolveSweep(*table,prior->profile.key()) || !profile.sameInputs(prior->profile) ||
            !(profile.word(0)&(1ull<<24)) || !(profile.word(1)&(1ull<<24)) ||
            !pxieTomicStreamTagValid(requestedTag,PXIeStampAPI)) return false;
        // Recompute both DACs before opening PCI. Only the new private
        // copy changes. The original sweep remains centered for later rounds.
        if (requestedTag && !profile.heldPosition(*table,(requestedTag<<16)|profile.key())) return false;
        if (marker && (requestedTag || !gate.configure(*table,profile,marker))) return false;
        tag=uint32_t(requestedTag);
        phase=1;
        return true;
    }
    bool ready() const {return phase==1 && !r.attempted && profile.word(0) && profile.word(1) &&
        (!gate.tag || (!tag && gate.matches(profile)));}
    bool outputsIdle() {
        if (!serial.command(2) || !serial.is(0x20a30,0) || !serial.is(0x20a34,0) ||
            !serial.is(0x20a10,0)) return false;
        ++checks;
        return true;
    }
    bool apply() {
        if (!ready() || !r.begin()) return false;
        c.start=c.timer.nowUS();
        phase=2;
        if (!serial.identity() || !outputsIdle() || !serial.selectNormal() ||
            !serial.enable(profile) || !serial.identity() || !outputsIdle()) return false;
        // Check before advertising readiness on either stream or listener.
        if (profile.loadMask && (!c.get(0x201f8,readyStatus) ||
            !record::inputMatches(readyStatus,profile.loadMask))) return r.fail(record::Error::status);
        // Establish both center points before allowing a possible internal
        // stimulus. Every transfer must still use these center points.
        for (unsigned i=0;i<2;++i) {
            if (serial.offsets[i]!=profile.bias[i][analog::center] ||
                serial.capacitors[i]!=profile.cap[i]) return r.fail(record::Error::context);
        }
        const auto us=c.timer.nowUS()-c.start;
        if (us<serial.spent || us>=160000) return r.fail(record::Error::timeout);
        atArm=serial.writes;
        if (gateSource()) {
            watching=true;
            if (!analog::selectComparator(serial,profile,channel,rising) || serial.writes!=atArm+15 ||
                serial.uncertain || serial.touched!=3 || !serial.identity()) return r.fail(record::Error::state);
        }
        const auto total=watching ? c.timer.nowUS()-c.start:us;
        if (total<serial.spent || total>=160000) return r.fail(record::Error::timeout);
        setupUS=uint32_t(total);
        prepared=true;
        phase=3;
        return true;
    }
    template<class Arm> bool stepStart(Producer &p,uint64_t &epoch,Arm arm) {
        if (phase!=3 || !prepared || !p.stepShape() || p.stepTag!=gate.tag ||
            atArm!=serial.writes || !atArm || !gate.matches(profile)) return r.fail(record::Error::context);
        c.start=c.timer.nowUS();
        if (!gate.start(serial,profile,epoch,arm) || serial.writes!=atArm+gate.setupWrites() ||
            serial.uncertain || serial.touched!=3) return r.fail(record::Error::state);
        p.stepProof[0]=gate.anchor();
        p.stepProof[1]=gate.levels();
        p.stepProof[2]=gate.point(gate.last());
        return gate.quiet() ? p.waitExpired():p.stepReady();
    }
    bool release() {
        if (!r.attempted || r.finished || phase<2 || phase>3 || c.lost) return false;
        // Called only after the acquisition controller confirms idle.
        c.cleaning=true;
        c.cleanupStart=c.timer.nowUS();
        phase=4;
        r.finished=true;
        const bool stable=prepared && pairMoves==(internalStep()?4u:0u) &&
            serial.writes==atArm+gate.setupWrites()+(watching?15:0)+7*pairMoves;
        // A bad status must not prevent attempts to undo the relay/DAC
        // changes while identity, power and the serial interface are intact.
        const bool neutral=!gate.tag || gate.releaseGate(serial);
        const bool isolated=!gate.tag || (neutral && gate.pins==31 && gate.idle(serial,5));
        if (c.lost || serial.uncertain || !serial.command(2) || !serial.identity()) return false;
        if (serial.selecting && !serial.restoreSource()) return false;
        if (watching && !analog::writeLevels(serial,profile,channel,false)) return false;
        if (gate.source && !analog::writeLevels(serial,profile,gate.channel,false)) return false;
        if (serial.touched && !serial.release()) return false;
        if ((gate.source || watching) && !serial.condition(2,analog::cold,0)) return false;
        if (!serial.identity() || !outputsIdle()) return false;
        if (!neutral || !isolated || (gate.tag && !gate.idle(serial,6))) return r.fail(record::Error::restore);
        if (profile.loadMask && (!c.get(0x201f8,releasedStatus) ||
            !record::inputMatches(releasedStatus,0))) return r.fail(record::Error::status);
        returned=true;
        const auto us=c.timer.nowUS()-c.cleanupStart;
        if (us>=Control::cleanupUS) return r.fail(record::Error::timeout);
        releaseUS=uint32_t(us);
        phase=5;
        return stable && ok();
    }
    bool ok() const {
        if (profile.loadMask ? !record::inputMatches(readyStatus,profile.loadMask) ||
            !record::inputMatches(releasedStatus,0) : (readyStatus || releasedStatus)) return false;
        if (probeRequested && (!probe.ok() || tag || gate.tag || paired || watching ||
            !ProbePulse::setting(profile.key(),probe.passive) || profile.acMask || profile.loadMask)) return false;
        const unsigned activeWait=internalStep()?120000:0;
        if (pairMoves!=(internalStep()?4u:0u)) return false;
        const unsigned extra=gate.extraWrites()+(watching?22:0)+7*pairMoves;
        const unsigned extraCommands=gate.extraCommands()+(watching?9:0)+3*pairMoves;
        const unsigned extraUS=gate.extraWait()+(watching?2000:0)+activeWait;
        if (watching!=gateSource() || (paired && (!PXIeDuoGatePositions(paired,tag,PXIeStampAPI) || gate.tag ||
            profile.key()!=PXIeDuoGatePreset(paired,PXIeStampAPI) || serial.writes<extra ||
            serial.commands<extraCommands || serial.spent<extraUS ||
            (watching && (releaseUS<1000 || setupUS<1000))))) return false;
        if (gate.tag && (!gate.complete() || !gate.matches(profile) || tag ||
            r.reads!=r.readyPolls+97+6*gate.issued || serial.writes<extra || serial.commands<extraCommands ||
            serial.spent<extraUS || releaseUS<1000)) return false;
        return prepared && returned && r.attempted && r.finished && !r.code &&
               r.error==record::Error::none && !c.lost && phase==5 && checks==3 &&
               !serial.uncertain && !serial.touched && serial.returned &&
               r.writes==serial.writes+gate.controlWrites()+unsigned(watching) && r.readyPolls>=2*serial.commands &&
               // Two individually bounded ready loops per command. The other
               // identity, output and source checks consume at least 60 reads.
               r.readyPolls<=2*record::maxPolls*serial.commands &&
               r.reads>=r.readyPolls+60 && r.reads<=Control::readBudget &&
               setupUS+releaseUS+(gate.tag ? extraUS-1000:activeWait)>=serial.spent &&
               profile.acMask==((tag>>8)&3u) && profile.loadMask==(tag>>10) &&
               serial.latchProof()==pxieTomicSweepProof(profile.key(),PXIeStampAPI,profile.acMask,profile.loadMask) &&
               profile.fixedAccounting(atArm,serial.writes-extra,serial.commands-extraCommands,serial.spent-extraUS);
    }
};

} // namespace topaz::stream
