#pragma once
#include "../DMA/DMALink.hpp"

// PXIe-5160 clock controller. The PLL is initialized and both input
// channels are already aligned. This is never a general register API.
// See trace_external_clock.py (NI 26.8, k3599/3588/3597/3586/3593).
namespace topaz::clockInput {
constexpr uint32_t mux=0x20e00, reset=0x20e14, meter=0x20e24;
constexpr uint32_t serial=0x20e54, data=0x20e5c, ready=0x20e58;
constexpr uint32_t pll=0x020a1710, disable=0x5b007a;
constexpr uint32_t restoreWords[]={0x5b0012,0x100004,0xf29};
constexpr uint32_t baseline=0x10df,externalRef=0x20df,externalSample=0x10dd;
constexpr uint32_t nominal=156250, tolerance=1562;
constexpr uint32_t waitUS=572000, limitUS=2800000;
constexpr uint32_t captureLimitUS=6500000, acquisitionCounts=16;
enum class Mode:uint32_t { local=1, reference, sample };
struct Request {
    uint64_t token=0;
    Mode mode() const {return Mode(unsigned(token>>32)&255u);}
    uint32_t hz() const {return uint32_t(token);}
    bool valid() const {
        if (uint32_t(token>>32)!=(uint32_t(PXIeClockInputTag)|uint32_t(mode()))) return false;
        if (mode()==Mode::sample) return hz()>=1250000000u && hz()<=2500000000u;
        return (mode()==Mode::reference || mode()==Mode::local) && hz()==10000000u;
    }
    uint32_t target() const {
        return mode()==Mode::sample ? externalSample:mode()==Mode::reference ? externalRef:baseline;
    }
    uint32_t expected() const {return mode()==Mode::sample ? hz()/16000u:nominal;}
};
enum class Outcome:uint32_t { unchecked, verified, noLock, noSignal, wrongRate, unstable, resetTimeout, armDrift };
enum class Fault:uint32_t { none, request, pci, offline, busy, baselineClock, serialBusy, timeout,
                           readback, restore, countTimeout, unsafe, adc };

// The rising reset strobe can return the ADC interface to 0x10805
// independently of the PLL lock and clock meter. Report the alignment,
// internal pattern and factory trim readback separately from mux writes.
struct Alignment {
    uint32_t initial=0,writes=0,pattern=0,trim=0,verified=0,stage=0,error=0,at=0,value=0;
    uint32_t lanes=0xffffffff;
    uint64_t elapsed=0;
    bool ok() const {
        return (initial==0x10805 || initial==0x8e0) && writes==PXIeAlignFixedWrites+200u+(initial==0x10805) &&
            pattern==4 && trim>=236 && trim<=1760 && (trim-212)%3==0 &&
            stage==4 && !error && verified==15 && elapsed>=701000 && elapsed<5300000;
    }
    uint32_t summary() const {
        if (!ok()) return 0;
        return (initial==0x10805 ? 1u:0u) | (writes<<1) | (pattern<<10) | (trim<<14) | (verified<<25);
    }
};
template<class Timer> struct ClockTimer {
    Timer &base;
    uint32_t clock;
    uint32_t clockControl() const {return clock;}
    uint64_t nowUS() const {return base.nowUS();}
    void pause() {base.pause();}
    void delayUS(uint32_t us) {base.delayUS(us);}
};
struct Report {
    Request q{};
    Outcome result=Outcome::unchecked;
    Fault fault=Fault::none;
    uint32_t before=0,after=0,first=0,second=0,low=0,high=0,lock=0;
    uint32_t selected=0,back=0,asserted=0,released=0,reads=0,writes=0;
    uint32_t last=0,at=0;
    uint64_t elapsed=0;
    Alignment externalADC{},backplaneADC{};
    bool idleBefore=false,idleAfter=false,restored=false;
    uint32_t armFirst=0,armSecond=0,armLow=0,armHigh=0;
    uint32_t endFirst=0,endSecond=0,endLow=0,endHigh=0;
    uint64_t captureUS=0;
    bool entered=false,completed=false;
    bool rate(uint32_t a,uint32_t b,uint32_t lo,uint32_t hi) const {
        return close(a,q.expected(),acquisitionCounts) && close(b,q.expected(),acquisitionCounts) &&
            close(a,b,acquisitionCounts) && (q.mode()==Mode::reference ? !lo && !hi :
              q.mode()==Mode::sample && hi>=lo && hi-lo<=tolerance &&
              close(lo,q.expected()) && close(hi,q.expected()));
    }
    // A pair on each side of alignment separates loss while realigning
    // from loss after arming. Also bound the spread across the entire run.
    static bool together(uint32_t a,uint32_t b,uint32_t c,uint32_t d) {
        return close(a,c,acquisitionCounts) && close(a,d,acquisitionCounts) &&
               close(b,c,acquisitionCounts) && close(b,d,acquisitionCounts);
    }
    bool armStable() const {
        return rate(first,second,low,high) && rate(armFirst,armSecond,armLow,armHigh) &&
               together(first,second,armFirst,armSecond);
    }
    bool endStable() const {
        return armStable() && rate(endFirst,endSecond,endLow,endHigh) &&
               together(first,second,endFirst,endSecond) && together(armFirst,armSecond,endFirst,endSecond);
    }
    bool captured() const {
        return entered && completed && externalADC.ok() && captureUS && captureUS<captureLimitUS && good() &&
            endStable();
    }
    bool fail(Fault e) {if (fault==Fault::none) fault=e;return false;}
    static bool close(uint32_t x,uint32_t y,unsigned band=tolerance) {
        return x>=y ? x-y<=band:y-x<=band;
    }
    bool sequence() const {
        if (q.mode()==Mode::local)
            return writes==4 && result==Outcome::verified && elapsed>=5000 && !asserted && !released && !lock;
        const bool sampled=q.mode()==Mode::sample;
        if (elapsed<waitUS || (sampled && lock) || !backplaneADC.ok()) return false;
        if (result==Outcome::resetTimeout) return writes==(sampled ? 19u:13u) && (!(asserted&4) || (released&4));
        if (!(asserted&4) || (released&4)) return false;
        if (result==Outcome::noLock) return !sampled && lock && (writes==16 || writes==18);
        const bool drift=result==Outcome::armDrift;
        if (drift && (entered || completed || captureUS || !externalADC.ok() ||
            !rate(first,second,low,high) || armStable() ||
            ((armFirst|armSecond|armLow|armHigh)&0x80000000u) ||
            (!sampled && (armLow|armHigh)))) return false;
        const auto extra=entered ? 4u:drift ? 2u:0u;
        return writes==(sampled ? 23u:18u)+extra && !lock &&
            elapsed>=(sampled?waitUS:2*waitUS)+5000u*(1+extra/2);
    }
    bool clean() const {
        return q.valid() && result!=Outcome::unchecked && fault==Fault::none && restored &&
            idleBefore && idleAfter && close(before,nominal) && close(after,nominal) &&
            selected==q.target() && back==baseline && reads>=84 && reads<=10000 &&
            at==meter && last==after && sequence() && elapsed<limitUS;
    }
    bool good() const {
        return clean() && result==Outcome::verified && first && second &&
            (q.mode()==Mode::local || ((asserted&4) && !(released&4))) && close(first,q.expected()) &&
            close(second,q.expected()) && close(first,second) &&
            (q.mode()==Mode::sample ? low && high>=low && high-low<=tolerance:lock==0);
    }
    void encode(uint64_t *v,uint64_t id) const {
        v[0]=PXIeStampAPI;v[1]=id;v[2]=q.token;
        v[3]=dma::pair(uint32_t(fault),uint32_t(result));
        v[4]=dma::pair(before,after);v[5]=dma::pair(first,second);
        v[6]=dma::pair(low,high);v[7]=dma::pair(selected,back);
        v[8]=dma::pair(asserted,released);v[9]=dma::pair(lock,restored);
        v[10]=dma::pair(reads,writes);v[11]=elapsed;
        v[12]=dma::pair(at,last);v[13]=dma::pair(idleBefore|(backplaneADC.summary()<<1),idleAfter|uint32_t(backplaneADC.elapsed<<1));
        v[14]=dma::pair(clean(),good());v[15]=0x434c4b31;
    }
};

// No control may reach another function or another clock register.
// After a dirty switch, restoration gets its own bounded time budget.
// The standalone check never enables PCI mastering. The optional held
// acquisition starts and ends at PCI command zero and owns its own DMA.
template<class PCI,class Timer,class Aligner> struct Probe {
    PCI *pci;
    uint8_t bar;
    Timer &timer;
    uint32_t *online;
    Report &r;
    Aligner aligner;
    uint64_t start=0;
    bool gone=false,dirty=false,restoring=false;
    bool pciState(uint16_t expected) {
        if (gone || !online || !__atomic_load_n(online,__ATOMIC_ACQUIRE)) {
            gone=true;return r.fail(Fault::offline);
        }
        uint16_t v=0xffff;
        pci->ConfigurationRead16(4,&v);
        return v==expected || r.fail(Fault::pci);
    }
    bool live() {
        if (gone || !__atomic_load_n(online,__ATOMIC_ACQUIRE)) {
            gone=true;return r.fail(Fault::offline);
        }
        return timer.nowUS()-start<(restoring ? limitUS:limitUS/2) || r.fail(Fault::timeout);
    }
    bool idle() {
        if (!live() || !pciState(2)) return false;
        dma::Report s{};
        const auto fault=dma::snapshot(pci,bar,timer,timer.nowUS(),s,online);
        r.reads+=s.reads;
        if (fault!=dma::Error::none || s.reads!=42 || s.active || s.stopped!=0xffff ||
            !dma::link::idle(s,true)) {
            r.at=s.lastOffset;r.last=s.last;
            if (s.last==0xffffffffu) gone=true;
            return r.fail(Fault::busy);
        }
        return live();
    }
    bool get(uint32_t at,uint32_t &value) {
        if (!live() || r.reads>=(restoring ? 9900u:5000u)) return r.fail(Fault::timeout);
        value=0xffffffffu;
        pci->MemoryRead32(bar,at,&value);
        r.at=at;r.last=value;++r.reads;
        if (value==0xffffffffu) {gone=true;return r.fail(Fault::offline);}
        return live();
    }
    bool put(uint32_t at,uint32_t value) {
        if (!live() || !pciState(2) || r.writes>=(restoring ? 32u:14u)) return r.fail(Fault::unsafe);
        if (!((at==mux && (value==baseline || value==r.q.target())) ||
              (at==meter && value==1) || (at==reset && (value==1 || value==2 || value==4)) ||
              (at==serial && value==pll) ||
              (at==data && ((value==disable && !restoring && r.q.mode()==Mode::sample) ||
                   (restoring && (value==restoreWords[0] || value==restoreWords[1] || value==restoreWords[2]))))))
            return r.fail(Fault::unsafe);
        pci->MemoryWrite32(bar,at,value);
        ++r.writes;
        return live();
    }
    bool delay(unsigned us) {
        if (!live()) return false;
        const auto from=timer.nowUS();
        timer.delayUS(us);
        return (timer.nowUS()-from>=us && live()) || r.fail(Fault::timeout);
    }
    bool waitFor(uint32_t at,uint32_t mask,uint32_t want,unsigned us,uint32_t &answer) {
        const auto began=timer.nowUS();
        for (unsigned trial=0;trial<1000;++trial) {
            if (!get(at,answer) || timer.nowUS()-began>=us) return false;
            if ((answer&mask)==want) return true;
            if (!delay(at==reset ? 200:20)) return false;
        }
        return false;
    }
    bool measure(uint32_t &value) {
        uint32_t sample=0;
        return (put(meter,1) && waitFor(meter,0x80000000,0,10000,sample) &&
                get(meter,value) && sample==value && !(value&0x80000000)) || r.fail(Fault::countTimeout);
    }
    bool serialWrite(uint32_t word) {
        uint32_t v=0;
        return (waitFor(ready,1,1,20000,v) && put(data,word) && put(serial,pll) &&
                waitFor(ready,1,1,20000,v)) || r.fail(Fault::serialBusy);
    }

    bool route(uint32_t clock,uint32_t &readback) {
        dirty=true;
        return (put(mux,clock) && get(mux,readback) && readback==clock) || r.fail(Fault::readback);
    }
    bool restart(uint32_t &asserted,uint32_t &released) {
        // Even on a missing source always request release. Do not infer
        // lock from the reset acknowledgement. Sticky loss is bit 3.
        if (!put(reset,1)) return false;
        const bool ok=waitFor(reset,4,4,150000,asserted);
        if (!put(reset,2)) return false;
        return waitFor(reset,4,0,150000,released) && ok;
    }
    bool ack(uint32_t &value) {return get(reset,value) && put(reset,4);}
    bool locked(uint32_t &value) {
        uint32_t a=0,b=0;
        if (!ack(a) || !delay(5000) || !ack(b)) return false;
        value=a|b;
        return true;
    }
    bool select() {
        const bool local=r.q.mode()==Mode::local;
        if (local) {
            if (!get(mux,r.selected) || r.selected!=baseline) return r.fail(Fault::readback);
        } else {
            if (!route(r.q.target(),r.selected)) return false;
            if (!restart(r.asserted,r.released)) {
                r.result=Outcome::resetTimeout;
                return false;
            }
            if (r.q.mode()==Mode::sample) {
                if (!serialWrite(disable)) return false;
            } else {
                uint32_t first=0;
                if (!ack(first) || !delay(waitUS) || !locked(r.lock)) return false;
                if (r.lock) {r.result=Outcome::noLock;return false;}
            }
        }
        if (!measure(r.first) || !delay(5000) || !measure(r.second)) return false;
        if (!r.first || !r.second) {r.result=Outcome::noSignal;return false;}
        if (!Report::close(r.first,r.q.expected()) || !Report::close(r.second,r.q.expected())) {
            r.result=Outcome::wrongRate;return false;
        }
        if (!Report::close(r.first,r.second)) {r.result=Outcome::unstable;return false;}
        if (r.q.mode()==Mode::sample) {
            if (!get(0x20e30,r.low) || !get(0x20e2c,r.high)) return false;
            if ((r.low|r.high)&0x80000000u) return r.fail(Fault::readback);
            if (!r.low || r.high<r.low || r.high-r.low>tolerance) {
                r.result=Outcome::unstable;return false;
            }
        } else {
            uint32_t lock=0;
            if (!get(reset,lock)) return false;
            r.lock|=lock;
            if (r.lock) {r.result=Outcome::noLock;return false;}
        }
        r.result=Outcome::verified;
        return true;
    }
    bool alignADC(uint32_t clock,Alignment &record) {
        if (r.fault!=Fault::none || record.stage || !live() || !pciState(2) ||
            (clock!=baseline && clock!=r.q.target()) ||
            !get(0x20100,record.initial) || (record.initial!=0x10805 && record.initial!=0x8e0))
            return r.fail(Fault::adc);
        ClockTimer<Timer> active{timer,clock};
        dma::Report pre{};
        const auto t=timer.nowUS();
        const auto err=record.initial==0x10805 ? dma::snapshot<true>(pci,bar,active,t,pre,online):
                                                dma::snapshot(pci,bar,active,t,pre,online);
        r.reads+=pre.reads;
        if (err!=dma::Error::none || !dma::link::idle(pre,true) || !live() || !pciState(2)) {
            r.at=pre.lastOffset;r.last=pre.last;
            if (pre.last==0xffffffffu) gone=true;
            return r.fail(Fault::busy);
        }
        pci->ConfigurationWrite16(4,0);
        if (!pciState(0)) return false;
        const auto began=timer.nowUS();
        const bool ok=aligner.run(pci,bar,active,online,record);
        record.elapsed=timer.nowUS()-began;
        start+=record.elapsed;
        if (!pciState(0)) return false;
        if (!ok || !record.ok()) {
            r.at=record.at;r.last=record.value;
            if (record.value==0xffffffffu) gone=true;
            if (gone || restoring) return r.fail(Fault::adc);
            r.fail(Fault::adc);
        }
        // When the alternate path failed, only restore the clock source.
        // The caller revokes acquisition privileges on any alignment fault.
        pci->ConfigurationWrite16(4,2);
        return pciState(2) && ok && record.ok() && live();
    }
    bool restore() {
        restoring=true;
        if (gone) return false;
        if (r.entered) {
            uint32_t v=0;
            if (!pciState(2) || !get(0xa4,v) || v!=dma::link::originalMode) return r.fail(Fault::unsafe);
            for (unsigned i=0;i<16;++i)
                if (!get(0x2058+256*i,v) || (v&3)!=2) return r.fail(Fault::unsafe);
        }
        if (dirty) {
            uint32_t a=0,b=0,v=0;
            if (!route(baseline,r.back)) return r.fail(Fault::restore);
            const bool released=restart(a,b);
            if (!ack(v)) return r.fail(Fault::restore);
            if (r.q.mode()==Mode::sample) {
                for (auto word:restoreWords) if (!serialWrite(word)) return r.fail(Fault::restore);
            }
            if (!released || !delay(waitUS) || !ack(v) || !locked(v) || v) return r.fail(Fault::restore);
        }
        uint32_t status=0,signature=0;
        if (!get(mux,r.back) || r.back!=baseline || !get(reset,status) || status ||
            !get(0x20e08,signature) || signature!=0x80000440u ||
            !measure(r.after) || !Report::close(r.after,nominal))
            return r.fail(Fault::restore);
        if (dirty && (!alignADC(baseline,r.backplaneADC) || !measure(r.after) ||
                      !Report::close(r.after,nominal))) return r.fail(Fault::restore);
        r.idleAfter=idle();
        return r.idleAfter || r.fail(Fault::restore);
    }
    bool selectedClock() {
        uint32_t m=0,s=0,k=0;
        return (get(mux,m) && m==r.q.target() && get(0x20e08,s) && s==0x80000440u &&
                get(reset,k) && !k) || r.fail(Fault::readback);
    }
    bool checkRate(uint32_t &a,uint32_t &b,uint32_t &lo,uint32_t &hi) {
        if (!selectedClock() || !measure(a) || !delay(5000) || !measure(b)) return false;
        if (r.q.mode()==Mode::sample) {
            if (!get(0x20e30,lo) || !get(0x20e2c,hi)) return false;
            if ((lo|hi)&0x80000000u) return r.fail(Fault::readback);
        }
        return selectedClock();
    }
    template<class Capture> bool capture(Capture &fn) {
        if (r.result!=Outcome::verified || !r.rate(r.first,r.second,r.low,r.high) ||
            !selectedClock() || !pciState(2) || !alignADC(r.q.target(),r.externalADC) ||
            !checkRate(r.armFirst,r.armSecond,r.armLow,r.armHigh)) return false;
        if (!r.armStable()) {
            r.result=Outcome::armDrift;
            return false;
        }
        pci->ConfigurationWrite16(4,0);
        if (!pciState(0)) return false;
        const auto t=timer.nowUS();
        r.entered=true;
        const bool accepted=fn(r.q.target());
        r.captureUS=timer.nowUS()-t;
        // Separate wall clock limits for the instrument arm and PLL
        // switch. The arm retains all of its own timeout checks.
        start+=r.captureUS;
        if (!pciState(0)) return false;
        pci->ConfigurationWrite16(4,2);
        if (!pciState(2)) return false;
        if (!accepted || !r.captureUS || r.captureUS>=captureLimitUS) return r.fail(Fault::unsafe);
        if (!checkRate(r.endFirst,r.endSecond,r.endLow,r.endHigh)) return false;
        r.completed=r.endStable();
        return r.completed || r.fail(Fault::readback);
    }
    template<class Capture> bool runScoped(Capture *fn) {
        if (!r.q.valid() || !pci || !online || r.reads || r.writes || r.restored ||
            r.fault!=Fault::none || r.result!=Outcome::unchecked || !pciState(0)) return r.fail(Fault::request);
        start=timer.nowUS();
        pci->ConfigurationWrite16(4,2);
        if (pciState(2) && (r.idleBefore=idle())) {
            uint32_t status=0,signature=0,source=0;
            if (get(mux,source) && source==baseline && get(reset,status) && !status &&
                get(0x20e08,signature) && signature==0x80000440u && measure(r.before) && Report::close(r.before,nominal)) {
                if (select() && fn) capture(*fn);
                if (!gone && pciState(2)) restore();
            } else r.fail(Fault::baselineClock);
        }
        if (online && __atomic_load_n(online,__ATOMIC_ACQUIRE)) {
            pci->ConfigurationWrite16(4,0);
            r.restored=pciState(0);
        }
        r.elapsed=timer.nowUS()-start;
        if (!r.restored || !r.idleAfter) return r.fail(Fault::restore);
        if (r.result==Outcome::verified && !r.good()) return r.fail(Fault::readback);
        if (r.q.mode()==Mode::local && !r.good()) return r.fail(Fault::baselineClock);
        return r.clean();
    }
    bool run() {
        auto none=[](uint32_t){return false;};
        return runScoped<decltype(none)>(nullptr);
    }
    template<class Capture> bool acquire(Capture fn) {
        if (r.q.mode()==Mode::local || r.entered || r.completed || r.captureUS)
            return r.fail(Fault::request);
        return runScoped(&fn) && r.captured();
    }
};
} // namespace topaz::clockInput
