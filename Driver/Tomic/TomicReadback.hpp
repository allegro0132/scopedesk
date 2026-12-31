#pragma once
#include "../Topaz/TopazAnalog.hpp"
#include "TomicAdjust.hpp"

// A fixed ADC transfer on initialization or after a clock reset. No external codes, addresses or
// timing parameters. It never enables bus mastering or changes an input relay.
// The EEPROM image is the retained, redacted, checksummed copy from this card.
namespace topaz::tomic {
using record::Error;
using dma::pair;

struct TrimProof {
    static constexpr uint32_t maxStatus=4*(TrimSession::maxPolls+1);
    static constexpr uint32_t fixedReads=46; // SPI register reads outside k11774
    static constexpr uint32_t fixedWrites=212; // BAR writes, excluding the mailbox polls
    static constexpr uint32_t writeLimit=fixedWrites+3*maxStatus;
    static constexpr uint32_t readyLimit=2600, deadline=100000;
    record::Result control{};
    TrimSession::Values expected{},before{},after{};
    uint32_t preTrimmer[4]{},postTrimmer[4]{};
    uint32_t stage=0,selected=0xff,readbacks=0,beforeMask=0,afterMask=0;
    TrimSession::Result adjustment{};
    bool restoredSelector=false;
    static uint32_t pack(const PXIeTomicTrim &v) {
        return v.offset|(v.gain<<10)|(v.phase<<20);
    }
    // Mode 4 is the resident two-input adjustment. The one-channel rows
    // additionally need evidence of a factory adjustment on this card.
    bool resolve(const calibration::Result &cal,uint32_t mode=4) {
        if (!cal.ok() || (mode!=4 && !pxieTomicOneCalibrated(cal.image,sizeof cal.image,mode))) return false;
        // Only numeric sections survive redaction. Recheck the entire
        // section containing the four triples immediately before use.
        constexpr auto area=calibration::sections[5];
        uint16_t sum=0;
        for (unsigned i=area.begin;i<area.end;++i) sum+=cal.image[i];
        if (sum!=cal.actual[5] || sum!=cal.expected[5]) return false;
        uint32_t any=0,all=0x3fffffff;
        for (unsigned i=0;i<4;++i) {
            if (!pxieTomicTrimFor(cal.image,sizeof cal.image,mode,i,&expected[i])) return false;
            any|=pack(expected[i]); all&=pack(expected[i]);
        }
        // A completely blank or saturated group is not a usable factory set.
        return any && all!=0x3fffffff;
    }
    bool ok() const {
        const auto &r=control;
        const auto &a=adjustment;
        if (!r.attempted || !r.finished || r.error!=Error::none || stage!=6 ||
            r.flags!=(record::identified|record::safe|record::healthy|record::restored) ||
            r.afterMask!=65535 || r.stoppedMask!=65535 || !restoredSelector || selected>4 ||
            beforeMask!=15 || afterMask!=15 || a.fault!=TrimSession::Fault::none ||
            a.writes!=28 || a.committed!=15 || a.lane!=4 || a.reads<8 || a.reads>maxStatus ||
            readbacks!=fixedReads+a.reads || r.writes!=fixedWrites+3*a.reads ||
            r.readyPolls<258+4*a.reads || r.readyPolls>readyLimit ||
            r.reads!=92+r.readyPolls+readbacks || r.reads>PXIeStreamMaxReads || r.elapsed<500 || r.elapsed>=deadline) return false;
        for (unsigned i=0;i<4;++i)
            if (!TrimDelta::valid(before[i]) || !TrimDelta::valid(expected[i]) ||
                preTrimmer[i]>15 || postTrimmer[i]!=7 || a.mask[i]!=TrimDelta::all ||
                TrimDelta::compare(expected[i],after[i])) return false;
        return true;
    }
    // Words 8..11 are the actual pre/post readbacks. 12..15 carry the
    // independently requested triples, the two trimmers and the applied mask.
    void encode(uint64_t *out,uint64_t entry) const {
        const auto &r=control;
        const auto &a=adjustment;
        out[0]=PXIeStampAPI;
        out[1]=entry;
        out[2]=pair(uint32_t(r.error),stage);
        out[3]=pair(r.writes,r.reads);
        out[4]=pair(r.elapsed,r.readyPolls);
        out[5]=pair(r.flags,selected|(beforeMask<<8)|(a.committed<<12)|(afterMask<<16)|
                            (restoredSelector?1u<<20:0)|(ok()?1u<<21:0));
        out[6]=pair(a.writes,a.reads);
        out[7]=pair(readbacks,uint32_t(a.fault)|(a.lane<<8));
        for (unsigned i=0;i<4;++i) {
            out[8+i]=pair(pack(before[i]),pack(after[i]));
            out[12+i]=pair(pack(expected[i]),preTrimmer[i]|(postTrimmer[i]<<4)|(a.mask[i]<<8));
        }
    }
};

// Memory objects are selected outside ExternalMethod. Mapping a stream
// also requires the qualified source and a fresh or closed journal under
// the same device lock. A feed, legacy depth window or barrier is excluded.
inline bool permitsTrimMapping(const TrimProof *proof,bool full,bool joint,bool rolling) {
    return !proof || (proof->ok() && (unsigned(full)+unsigned(joint)+unsigned(rolling)==1));
}

// After a trim starts, only its evidence and the analog branch can
// follow. Never let an old connection start a different experiment.
inline bool permitsTrim(const TrimProof *proof,uint64_t selector) {
    if (!proof || selector==PXIeTopazQuery || selector==PXIeTrimQuery ||
        selector==PXIeCalibrationQuery || (selector>=PXIeCalibrationFirst &&
        selector<PXIeCalibrationFirst+PXIeCalibrationPages)) return true;
    if (!proof->ok()) return false;
#if defined(PXIE_FLEET)
    if ((selector>=PXIeDeepArm && selector<=PXIeDeepCommit) || selector==PXIeMultiRecord || selector==PXIeLiveRef || selector==PXIeLiveRefSelfTest || selector==PXIeClockInput || selector==PXIeBoardTemperature ||
        selector==PXIePanelOutput || selector==PXIeADCTone || selector==PXIeADCMap || selector==PXIeLivePhase || selector==PXIeSyncPulse ||
        selector==PXIeADCToneBurst || selector==PXIeADCTonePage) return true;
#endif
    return selector==PXIePFI1Continuous || selector==PXIeClockAlign || selector==PXIeTopazRecheck || selector==PXIeSenseStart || selector==PXIeSenseQuery ||
        (selector>=PXIeComparatorBegin && selector<=PXIeComparatorStop) ||
        (selector>=PXIeGateBegin && selector<=PXIeGateTimes) ||
        (selector>=PXIeAnalogStart && selector<=PXIeEdgeEventTrace) ||
        (selector>=PXIeEdgeWaveBank && selector<PXIeEdgeWaveBank+PXIeShotStride) ||
        (selector>=PXIeFullBegin && selector<=PXIeFullCommit) ||
        (selector>=PXIeInputBegin && selector<=PXIeInputQuery) ||
        (selector>=PXIeManualBegin && selector<=PXIeManualQuery) ||
        (selector>=PXIeRingFour && selector<=PXIeRingLast) ||
        (selector>=PXIeRolling4 && selector<=PXIeRolling270) ||
        (selector>=PXIeRollingPair4 && selector<=PXIeRollingPair270) ||
        (selector>=PXIeJointBegin && selector<=PXIeJointSixteenCommit) ||
        (selector>=PXIeJointInputEightBegin && selector<=PXIeJointInputSixteenCommit);
}

static_assert(PXIeTrimStart>=PXIeCalibrationFirst+PXIeCalibrationPages &&
              PXIeTrimQuery<PXIeAnalogStart && TrimProof::writeLimit<=PXIeStreamMaxWrites);
template<class PCI,class Timer> class ApplyTrim {
    // Reuse this exact serial protocol for fixed, reversible core identification.
    template<class,class> friend class CoreVisit;
    using Capture=record::Capture<PCI,Timer,true,true>;
    TrimProof &p;
    record::Result &r;
    Capture c;
    analog::Serial<Capture> serial;
    bool inTime() {
        return c.available() && (c.timer.nowUS()-c.start<TrimProof::deadline || r.fail(Error::timeout));
    }
    bool ready() {
        if (!inTime()) return false;
        uint32_t v=0;
        for (unsigned i=0;i<record::maxPolls;++i) {
            if (r.readyPolls>=TrimProof::readyLimit) return r.fail(Error::budget);
            ++r.readyPolls;
            if (!c.get(0x20e58,v)) return false;
            if (v&1) return inTime();
            c.timer.pause();
        }
        return r.fail(Error::serial);
    }
    bool put(uint32_t reg,uint32_t word) {
        if (r.writes>=TrimProof::writeLimit) return r.fail(Error::budget);
        return inTime() && c.put(reg,word);
    }
    bool send(uint32_t cmd,uint32_t word) {
        return serial.command(2) && ready() && put(0x20e5c,word) && put(0x20e54,cmd) && ready();
    }
    bool command(uint32_t word) { return send(0x02021710,word); }
    bool read(uint32_t reg,uint32_t &value) {
        if (p.readbacks>=TrimProof::fixedReads+TrimProof::maxStatus) return r.fail(Error::budget);
        if (!send(0x02020f10,reg) || !serial.command(2) || !ready() || !put(0x20e54,0x02031710) ||
            !ready() || !c.get(0x20e5c,value)) return false;
        ++p.readbacks;
        value&=0xffff;
        return value!=0xffff || r.fail(Error::read);
    }
    bool is(uint32_t reg,uint32_t wanted,uint32_t mask=0xffff) {
        uint32_t value=0;
        return read(reg,value) && ((value&mask)==wanted || r.fail(Error::identity));
    }
    bool identity() {
        return serial.identity() && serial.is(0x21030,0xd3) &&
               serial.is(fifo::configReg,0) && serial.is(fifo::statusReg,0x60202004) &&
               is(0,0x41c) && is(1,0x180|dma::converterMode(c.timer,0));
    }
    bool snapshot(bool post) {
        for (unsigned lane=0;lane<4;++lane) {
            uint32_t &trim=post?p.postTrimmer[lane]:p.preTrimmer[lane];
            auto &v=post?p.after[lane]:p.before[lane];
            if (!command(0x8f0001+lane) || !is(0x11,0,1) || !read(0x13,trim) ||
                !read(0x21,v.offset) || !read(0x23,v.gain) || !read(0x25,v.phase)) return false;
            if (trim>15 || !TrimDelta::valid(v) ||
                (post && (trim!=7 || TrimDelta::compare(v,p.expected[lane])))) return r.fail(Error::status);
            (post?p.afterMask:p.beforeMask)|=1u<<lane;
        }
        return true;
    }
    struct Wire {
        ApplyTrim &owner;
        bool command(uint32_t word) { return owner.command(word); }
        bool status(uint32_t &v) { return owner.read(0x11,v); }
        uint64_t nowUS() const { return owner.c.timer.nowUS(); }
    };
    bool once() {
        p.stage=1;
        if (!c.preflight() || !identity() || !read(0x0f,p.selected) || p.selected>4)
            return r.fail(Error::identity);
        p.stage=2;
        if (!snapshot(false)) return false;
        p.stage=3;
        TrimSession session;
        Wire wire{*this};
        const bool applied=session.apply(p.expected,wire);
        p.adjustment=session.evidence();
        if (!applied || !session.matches(p.expected)) return r.fail(Error::serial);
        if (!serial.delay(500) || !inTime()) return false;
        p.stage=4;
        if (!snapshot(true)) return false;
        p.stage=5;
        if (!command(0x8f0000+p.selected) || !is(0x0f,p.selected)) return false;
        p.restoredSelector=true;
        if (!identity() || !c.health() || !inTime()) return r.fail(Error::cleanup);
        r.flags|=record::healthy;
        return true;
    }
public:
    ApplyTrim(PCI *pci,uint8_t bar,Timer &timer,TrimProof &out,uint32_t *online):
        p(out),r(out.control),c{pci,bar,timer,r,online},serial{c} {}
    void run(const calibration::Result *cal) {
        if (!r.begin()) return;
        r.finished=true;
        // The row always belongs to the mode this port aligned.
        const uint32_t mode=dma::converterMode(c.timer,0);
        if (!cal || !p.resolve(*cal,mode==PXIeADCMode ? 4u:mode) || !c.online) { r.fail(Error::context); return; }
        c.start=c.timer.nowUS();
        if (!inTime() || !serial.command(0)) return;
        // No further SPI on any fault, even if part of a core is staged.
        // A failed binding is retired; only restore the PCI command here.
        if (serial.set(2) && !once()) r.fail(Error::context);
        if (serial.set(0)) r.flags|=record::restored;
        else r.fail(Error::restore);
        const uint64_t elapsed=c.timer.nowUS()-c.start;
        r.elapsed=uint32_t(elapsed);
        if (elapsed>=TrimProof::deadline) r.fail(Error::timeout);
        if (r.error==Error::none) {
            p.stage=6;
            if (!p.ok()) r.fail(Error::context);
        }
    }
};
} // namespace topaz::tomic
