#pragma once
#include "TomicClockInput.hpp"
#include "../../Shared/Headers/TomicLiveIO.h"

// All four converter cores on one input, 90 degrees apart, for one held
// acquisition or a complete hardware Multi-Record session. The converter needs a full SYNC and alignment after any
// mode change, plus the factory adjustment belonging to that mode. Every
// other path on the card assumes the two-input mode, so it is brought back,
// realigned and read back before the method returns. The FPGA, the clock,
// the front relays and the transfer layout stay as they are.
namespace topaz::oneChannel {
using clockInput::Alignment;
constexpr uint32_t twoInput=4, limitUS=12000000, captureLimitUS=6500000;
static_assert(clockInput::captureLimitUS==captureLimitUS);

template<class Timer> struct ModeTimer {
    Timer &base;
    uint32_t mode;
    uint32_t clockControl() const {return dma::expectedClock(base,0);}
    uint32_t converterMode() const {return mode;}
    uint64_t nowUS() const {return base.nowUS();}
    void pause() {base.pause();}
    void delayUS(uint32_t us) {base.delayUS(us);}
};

enum class Fault:uint32_t { none, request, pci, offline, busy, adc, capture, timeout, restore };

struct Report {
    uint32_t key=0;
    Fault fault=Fault::none;
    Alignment enter{},leave{};
    bool entered=false,completed=false,restored=false,streaming=false,unsafe=false;
    // STOP can reach the session during alignment. A clean, empty
    // cancellation can run within one microsecond tick of the timer.
    bool stoppedBeforeArm=false;
    bool timed() const {return captureUS || (streaming && stoppedBeforeArm);}
    bool sameGroup() const {
        return (enter.lanes&255u)<11 && enter.lanes==(enter.lanes&255u)*0x01010101u;
    }
    // The ring has its own heartbeat, DMA deadlines and STOP protocol.
    // Bound both mode changes without imposing a time limit on Live.
    bool inTime() const {
        return elapsed && elapsed>=captureUS && elapsed-(streaming ? captureUS:0)<limitUS;
    }
    uint32_t reads=0,at=0,last=0;
    uint64_t captureUS=0,elapsed=0;
    uint32_t mode() const {return pxieLiveOneMode(key);}
    bool fail(Fault e) {if (fault==Fault::none) fault=e;return false;}
    // The card is back in the state in which every other method expects it.
    bool clean() const {
        return mode() && restored && leave.ok() && inTime();
    }
    // Lane phases are reported and not judged here. The host only weaves
    // a record whose four lanes flash in the same transfer group.
    bool captured() const {
        return clean() && fault==Fault::none && enter.ok() && entered && completed &&
            timed() && (streaming ? sameGroup():captureUS<captureLimitUS);
    }
    void encode(uint64_t *v,uint64_t id) const {
        v[0]=PXIeStampAPI;v[1]=id;
        v[2]=dma::pair(key,mode());
        v[3]=dma::pair(uint32_t(fault),(entered ? 1u:0u)|(completed ? 2u:0u)|(restored ? 4u:0u));
        v[4]=dma::pair(enter.summary(),leave.summary());
        v[5]=dma::pair(uint32_t(enter.elapsed),uint32_t(leave.elapsed));
        v[6]=dma::pair(enter.lanes,leave.lanes);
        v[7]=dma::pair(enter.stage,enter.error);
        v[8]=dma::pair(enter.at,enter.value);
        v[9]=dma::pair(leave.stage,leave.error);
        v[10]=dma::pair(leave.at,leave.value);
        v[11]=captureUS;v[12]=elapsed;
        v[13]=dma::pair(at,last);
        v[14]=dma::pair(clean(),captured());
        v[15]=PXIeLiveOneTag;
    }
};

// Aligner is clockInput::Relock in the driver. It starts and ends with
// PCI command zero and has no path to DMA, relays or persistent storage.
template<class PCI,class Timer,class Aligner> struct Scope {
    PCI *pci;
    uint8_t bar;
    Timer &timer;
    uint32_t *online;
    Report &r;
    Aligner aligner;
    bool gone=false;
    bool present() {
        if (!gone && online && __atomic_load_n(online,__ATOMIC_ACQUIRE)) return true;
        gone=true;
        return r.fail(Fault::offline);
    }
    bool command(uint16_t expected) {
        if (!present()) return false;
        uint16_t v=0xffff;
        pci->ConfigurationRead16(4,&v);
        return v==expected || r.fail(Fault::pci);
    }
    bool set(uint16_t value) {
        if (!present()) return false;
        pci->ConfigurationWrite16(4,value);
        return command(value);
    }
    // Read-only. No engine may be running and no descriptor may be left
    // before the sampling clocks of the converter are stopped by SYNC.
    bool idle(Alignment &a) {
        a.initial=0xffffffff;
        pci->MemoryRead32(bar,0x20100,&a.initial);
        ++r.reads;
        r.at=0x20100;r.last=a.initial;
        if (a.initial==0xffffffff) gone=true;
        if (a.initial!=0x8e0 && a.initial!=0x10805) return r.fail(Fault::adc);
        dma::Report s{};
        const auto now=timer.nowUS();
        const auto fault=a.initial==0x10805 ? dma::snapshot<true>(pci,bar,timer,now,s,online):
                                             dma::snapshot(pci,bar,timer,now,s,online);
        r.reads+=s.reads;
        if (fault==dma::Error::none && !s.active && s.stopped==0xffff && dma::link::idle(s,true)) return present();
        r.at=s.lastOffset;r.last=s.last;
        if (s.last==0xffffffff) gone=true;
        return r.fail(Fault::busy);
    }
    bool align(uint32_t mode,Alignment &a) {
        if (a.stage || !command(0) || !set(2)) return false;
        const bool ready=idle(a);
        if (!set(0) || !ready) return false;
        ModeTimer<Timer> active{timer,mode};
        const auto start=timer.nowUS();
        const bool ok=aligner.run(pci,bar,active,online,a);
        a.elapsed=timer.nowUS()-start;
        if (a.value==0xffffffff) gone=true;
        if (!command(0)) return false;
        if (ok && a.ok()) return true;
        r.at=a.at;r.last=a.value;
        return r.fail(Fault::adc);
    }
    // The callback owns one complete acquisition, including its waveform
    // reads and its own PCI restore. A failed first alignment never arms.
    template<class Capture> bool acquire(Capture fn,bool ring=false) {
        // A used report stays as it is. It is the evidence of that one record.
        if (r.reads || r.elapsed || r.fault!=Fault::none) return false;
        if (!pci || PXIeADCMode!=twoInput || !r.mode()) return r.fail(Fault::request);
        // Nothing has been changed yet, so there is nothing to bring back.
        if (!command(0)) return false;
        const auto start=timer.nowUS();
        r.streaming=ring;
        if (align(r.mode(),r.enter) && (!ring || r.sameGroup())) {
            r.entered=true;
            const auto at=timer.nowUS();
            const bool good=fn(r.mode());
            r.captureUS=timer.nowUS()-at;
            r.completed=good && command(0) && r.timed() && (ring || r.captureUS<captureLimitUS);
            if (!r.completed) r.fail(Fault::capture);
        } else if (ring && r.enter.ok() && !r.sameGroup()) r.fail(Fault::adc);
        // Also after a timeout, a cancelled wait or a refused alignment.
        // Only a missing device or an unexpected PCI state prevents it.
        r.restored=!gone && !r.unsafe && align(twoInput,r.leave);
        r.elapsed=timer.nowUS()-start;
        if (!r.inTime()) r.fail(Fault::timeout);
        if (!r.clean()) {
            r.restored=false;
            return r.fail(Fault::restore);
        }
        return r.captured();
    }
};
} // namespace topaz::oneChannel
