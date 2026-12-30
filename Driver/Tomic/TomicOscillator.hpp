#pragma once

#include "TomicJointSeries.hpp"
#include "../Topaz/TopazCalibration.hpp"
#include "../DMA/DMALink.hpp"
#include "../../Shared/Headers/TomicTables.h"

// Single-binding oscillator adjustment for two PXI_Clk10-locked Topaz
// boards. Never change the mux, oscillator frequency, TClk divider,
// ADC trim or EEPROM. Both admission paths require a stopped capture
// (archived Buffer series or sealed Live pair). No user-supplied DAC code.
namespace topaz::oscillator {

constexpr bool wiring(bool source,uint64_t base) {return base==(source ? (34u<<8)|2u:3u);}

constexpr uint32_t periodAS=400000000u, halfFS=200000u, testFS=100000u;
constexpr uint32_t settleUS=572000, timeoutUS=1500000, polls=2000;
constexpr uint32_t command=0x06061701u;
static_assert(PXIeClockSeriesLimit==7 && PXIeJointSeriesLimit==4);

struct Request {
    uint64_t wire;
    constexpr unsigned step() const {return unsigned(wire>>32)&255;}
    constexpr uint32_t amount() const {return uint32_t(wire);}
    constexpr bool valid(bool source) const {
        return step()>=1 && step()<=4 && (wire>>32)==(PXIeClockAlignTag|step()) &&
            (source || step()==1 || step()==4 ? amount()==halfFS :
             step()==2 ? amount()==halfFS+testFS:amount()<=2*halfFS);
    }
    constexpr int32_t fs() const {return int32_t(amount())-int32_t(halfFS);}
};

struct Scale {
    uint32_t zero=0,stepAS=0;
    bool load(const calibration::Result &cal) {
        if (!cal.ok()) return false;
        constexpr auto region=calibration::sections[5];
        static_assert(region.begin<=8120 && region.end>=8128);
        uint16_t sum=0;
        for (unsigned i=region.begin;i<region.end;++i) sum+=cal.image[i];
        if (sum!=cal.actual[5] || sum!=cal.expected[5]) return false;
        // Field 37 is positive binary32, 10^18 AS per second. Restrict
        // the exponent before shifting. No floating point in DriverKit.
        const uint32_t slope=pxieTomicU32(cal.image,8120);
        const uint32_t exponent=slope>>23;
        if (exponent<171 || exponent>173) return false;
        const uint64_t hz=uint64_t(0x800000|(slope&0x7fffff))<<(exponent-150);
        const auto step=(1000000000000000000ull+hz/2)/hz;
        const auto z=pxieTomicU32(cal.image,8124);
        if (step<10000 || step>30000 || !z || z>=65535 ||
            z+(periodAS+step/2)/step>=65535) return false;
        zero=z;stepAS=uint32_t(step);
        return true;
    }
    constexpr bool valid(uint32_t code) const {
        return zero && stepAS>=10000 && stepAS<=30000 && code>=zero && code<65535 &&
            code-zero<=(periodAS+stepAS/2)/stepAS;
    }
    // Matches k3596 with its zero-shadow initialization and unchanged
    // frequency. A wrapped request may change the whole-sample ambiguity.
    uint32_t code(uint32_t current,int32_t deltaFS) const {
        if (!current) return deltaFS==0 && valid(zero) ? zero:0;
        if (!valid(current) || deltaFS<-int32_t(halfFS) || deltaFS>int32_t(halfFS)) return 0;
        if (!deltaFS) return current;
        const int64_t phase=int64_t(current-zero)*stepAS+int64_t(deltaFS)*1000;
        const uint32_t reduced=uint32_t((phase+periodAS)%periodAS);
        const uint32_t result=zero+(reduced+stepAS/2)/stepAS;
        return valid(result)? result:0;
    }
};

enum class Error: uint32_t {
    none, target, calibration, disconnected, pci, idle, lock, serial, timing, restore, publish
};
struct Trial {
    Request request{};
    Scale scale{};
    Error error=Error::none;
    uint32_t prior=0,code=0,reads=0,writes=0,ready=0,checks=0,at=0,last=0;
    uint64_t elapsed=0;
    bool restored=false;
    // Only an admitted Live feedback step can use a previous correction.
    bool refine=false;
    int32_t correctionFS=0;
    bool fail(Error why) {if (error==Error::none) error=why;return false;}
    bool good() const {
        const bool set=code!=prior;
        return error==Error::none && restored && request.step() && scale.valid(code) &&
            code==scale.code(prior,request.fs()) && checks==2 &&
            writes==(set ? 5u:0u) && reads==84+ready+(set?3u:0u) &&
            (set ? ready>=2 && ready<=2*polls && elapsed>=settleUS : ready==0) &&
            elapsed<timeoutUS;
    }
    void encode(uint64_t *out,uint64_t entry,uint64_t reference) const {
        out[0]=PXIeStampAPI;out[1]=entry;out[2]=request.wire;out[3]=reference;
        out[4]=dma::pair(scale.zero,scale.stepAS);
        out[5]=dma::pair(prior,code);
        out[6]=dma::pair(reads,writes);
        out[7]=dma::pair(ready,checks);
        out[8]=elapsed;
        out[9]=dma::pair(restored,good());
        out[10]=uint32_t(error);
        out[11]=dma::pair(at,last);
        for (int i=12;i<16;++i) out[i]=0;
    }
};

struct Session {
    bool eligible=false;
    unsigned attempted=0,done=0;
    uint32_t current=0;
    bool allows(const analog::jointBurst::Series &s) const {
        return eligible && !s.phaseQualified && done==attempted && done<4 && s.complete() &&
               s.archived && s.pass==done+1 && (done==0)==(current==0);
    }
    bool accepts(bool source,const analog::jointBurst::Series &s,Request q) const {
        return q.valid(source) && allows(s) && q.step()==s.pass;
    }
    bool begin(bool source,const analog::jointBurst::Series &s,Request q,Trial &r) {
        if (!accepts(source,s,q)) return false;
        attempted=s.pass;
        r=Trial{};r.request=q;r.prior=current;
        return true;
    }
    void close(analog::jointBurst::Series &s,const Trial &r) {
        if (attempted!=done+1 || s.pass!=attempted || !s.archived || !s.complete() ||
            attempted!=r.request.step() || current!=r.prior || !r.good()) return;
        current=r.code;done=attempted;
        if (done==4) s.phaseQualified=true;
    }
    bool mayAcquire(const analog::jointBurst::Series &s,bool series,uint64_t base,bool source) const {
        if (!attempted) return !s.phaseQualified;
        return done==attempted && done<=4 && series && s.archived &&
            (done==4 ? s.phaseQualified && s.pass>=4 : !s.phaseQualified && s.pass==done) &&
            wiring(source,base);
    }
};

// k3588/k3596 at unchanged frequency. The only writes are the sticky
// lock acknowledgements and one bounded serial phase command per change.
// A no-change or validation request merely inspects the idle board.
template<class PCI,class Timer>
struct Set {
    PCI *pci;
    uint8_t bar;
    Timer &timer;
    uint32_t *online;
    Trial &r;
    uint64_t start=0;
    bool live() const {
        return (__atomic_load_n(online,__ATOMIC_ACQUIRE) && timer.nowUS()-start<timeoutUS) ||
               r.fail(Error::disconnected);
    }
    bool config(uint16_t expected) const {
        uint16_t v=0xffff;
        pci->ConfigurationRead16(4,&v);
        return v==expected;
    }
    bool idle() {
        if (!live() || !config(2)) return r.fail(Error::pci);
        // This helper checks the chip, FPGA, reference mux, status and
        // both independent stream gates. It never writes to the board.
        dma::Report snapshot{};
        auto fault=dma::snapshot(pci,bar,timer,timer.nowUS(),snapshot);
        r.reads+=snapshot.reads;
        if (fault!=dma::Error::none || snapshot.reads!=42 || snapshot.active ||
            snapshot.stopped!=0xffff || !dma::link::idle(snapshot,true)) {
            r.at=snapshot.lastOffset;r.last=snapshot.last;
            return r.fail(Error::idle);
        }
        ++r.checks;
        return live();
    }
    bool get(uint32_t at) {
        if (!live()) return false;
        r.at=at;r.last=0xffffffffu;
        pci->MemoryRead32(bar,at,&r.last);
        ++r.reads;
        return (r.last!=0xffffffffu && live()) || r.fail(Error::disconnected);
    }
    bool put(uint32_t at,uint32_t word) {
        if (!live() || !config(2) || r.writes>=5) return r.fail(Error::pci);
        pci->MemoryWrite32(bar,at,word);
        ++r.writes;
        return live();
    }
    bool status() {
        return get(0x20e14) && ((!r.last && put(0x20e14,4)) || r.fail(Error::lock));
    }
    bool mailbox() {
        const auto began=timer.nowUS();
        for (unsigned i=0;i<polls && timer.nowUS()-began<20000;++i) {
            if (!get(0x20e58)) return false;
            ++r.ready;
            if (r.last&1u) return timer.nowUS()-began<20000 || r.fail(Error::serial);
            timer.pause();
        }
        return r.fail(Error::serial);
    }
    bool change() {
        if (r.code==r.prior) return true;
        if (!status() || !mailbox() || !put(0x20e5c,r.code) ||
            !put(0x20e54,command) || !mailbox()) return false;
        const auto before=timer.nowUS();
        timer.delayUS(settleUS);
        if (!live() || timer.nowUS()-before<settleUS) return r.fail(Error::timing);
        return status() && status();
    }
    bool run(bool valid,bool source,const calibration::Result &cal) {
        if (!valid || !PXIeSharedClock || !pci || !online || !r.request.valid(source) ||
            r.error!=Error::none || r.restored || r.reads || r.writes || r.checks || r.code ||
            (r.request.step()==1)!=(r.prior==0)) return r.fail(Error::target);
        if (r.refine && (r.request.step()!=3 || r.request.fs() < -16000 || r.request.fs()>16000 ||
            (source ? r.correctionFS!=0:!r.request.fs()) ||
            r.correctionFS < -200000 || r.correctionFS>200000)) return r.fail(Error::target);
        if (!r.scale.load(cal) || (source && r.prior && r.prior!=r.scale.zero) ||
            (!source && r.request.step()==2 && r.prior!=r.scale.zero) ||
            (!source && r.request.step()==3 && !r.refine && r.prior!=r.scale.code(r.scale.zero,testFS)) ||
            (!source && r.refine && r.prior!=r.scale.code(r.scale.code(r.scale.zero,testFS),r.correctionFS)))
            return r.fail(Error::calibration);
        r.code=r.scale.code(r.prior,r.request.fs());
        if (!r.code) return r.fail(Error::calibration);
        if (r.refine && !source) {
            // A small feedback step must stay on the same physical branch.
            const int64_t motion=(int64_t(r.code)-r.prior)*r.scale.stepAS;
            const int64_t error=motion-int64_t(r.request.fs())*1000;
            if (!motion || error < -int64_t(r.scale.stepAS) || error>r.scale.stepAS)
                return r.fail(Error::calibration);
        }
        start=timer.nowUS();
        if (!live() || !config(0)) return r.fail(Error::pci);
        pci->ConfigurationWrite16(4,2);
        const bool ok=idle() && change() && idle();
        pci->ConfigurationWrite16(4,0);
        r.restored=config(0);
        r.elapsed=timer.nowUS()-start;
        if (!r.restored) return r.fail(Error::restore);
        if (!ok || !live() || !r.good()) return r.fail(Error::timing);
        r.at=r.last=0;
        return true;
    }
};

} // namespace topaz::oscillator
