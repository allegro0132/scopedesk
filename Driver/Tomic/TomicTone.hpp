#pragma once
#include "../Topaz/TopazAnalog.hpp"

// Volatile qualification of the internal calibration route. No trigger
// routing, ADC trim writes, DMA, PFI, flash or EEPROM operations.
namespace topaz::tone {
using record::Error;
using dma::pair;
constexpr unsigned count=PXIeToneFrames;
constexpr uint32_t source=analog::toneSource, fifoIdle=0x60202004;
constexpr uint32_t waitUS=20500+4*(42650+1000)+2*(100+500)+500+10000;
constexpr uint32_t latches=0x088aaa22;
static_assert(count==8 && PXIeADCMode==4 && fifo::count==96 && waitUS==206800);
constexpr bool next(uint64_t token,uint32_t previous) {
    return previous<0xffffffffu && uint32_t(token>>32)==PXIeToneTag && uint32_t(token)==previous+1;
}

struct Setup {
    uint32_t bias[2]{},cap[2]{};
    bool resolve(const calibration::Result &cal) {
        if (!cal.ok()) return false;
        for (unsigned section=3;section<=5;section+=2) {
            const auto &s=calibration::sections[section];
            uint16_t sum=0;
            for (unsigned i=s.begin;i<s.end;++i) sum+=cal.image[i];
            if (sum!=cal.actual[section] || sum!=cal.expected[section]) return false;
        }
        for (unsigned i=0;i<2;++i) {
            // In every mode-4 full-band DC table the hidden .631 V
            // row is immediately before the 1 V row. This is the only
            // caller using it. Never enable it in pxieTomicKeys.
            PXIeTomicKeys k{};
            PXIeTomicCompensation v{};
            if (pxieTomicKeys(i,50,0,0,1000,1,&k)!=PXIeTomicOK ||
                !pxieTomicCompensation(cal.image,sizeof cal.image,i,50,1000,&v) ||
                v.offset!=700+12*i || !v.code) return false;
            const double slope=pxieTomicF32(cal.image,k.slope-4);
            const double zero=pxieTomicF32(cal.image,k.zero-4);
            const double range=pxieTomicF32(cal.image,k.range-4);
            const uint32_t mid=pxieTomicU32(cal.image,k.mid-4);
            if (!(range>=0.631 && range<=0.631*1.5 && zero>=-range*.1 && zero<=range*.1 &&
                  slope>=40000 && slope<=60000 && mid>=24576 && mid<=40960)) return false;
            const double target=mid+(zero-.275)*slope+.5;
            if (!(target>=12000 && target<28001)) return false;
            bias[i]=uint32_t(target);
            cap[i]=v.code;
        }
        return true;
    }
};

struct Frame {
    uint32_t atUS,armed,done,writes;
    uint32_t raw[fifo::count];
};
struct Data {Frame rows[count];};
static_assert(sizeof(Data)==PXIeToneBytes && sizeof(Data)<=4096);
// Private to one signed client. Fill synchronously, release the hardware,
// then export small immutable pages. No PCI mapping survives capture.
constexpr unsigned pages=PXIeACBurstPages, extraFrames=pages*count;
static_assert(extraFrames==1024 && PXIeACBurstWords==20 && PXIeACPageWords==7);
constexpr bool extend(uint64_t token,uint32_t previous,uint32_t shortRound) {
    return previous && previous==shortRound && previous<UINT32_MAX &&
        uint32_t(token>>32)==PXIeACBurstTag && uint32_t(token)==previous+1;
}
struct Burst {
    Data blocks[pages]{};
    uint32_t frames=0,writes=0,reads=0,nextPage=1;
    uint64_t attachment=0,token=0;
    const Frame &at(unsigned k) const {return blocks[k/count].rows[k%count];}
    bool ok(uint32_t after,uint32_t before) const {
        if (frames!=extraFrames || reads!=16*extraFrames || !after || before<after+600) return false;
        uint32_t n=0;
        for (unsigned j=0;j<extraFrames;++j) {
            const auto &f=at(j);
            if (f.atUS<after || f.atUS>before-600 || !(f.armed&3) || !(f.done&2) ||
                f.armed==UINT32_MAX || f.done==UINT32_MAX ||
                !(f.writes==4 || (f.writes==5 && (f.armed&3)==1))) return false;
            after=f.atUS;
            n+=f.writes;
        }
        return n==writes;
    }
    bool seal(uint64_t id,uint64_t tag,uint32_t after,uint32_t before) {
        if (!id || attachment || token || nextPage!=1 || uint32_t(tag>>32)!=PXIeACBurstTag ||
            uint32_t(tag)<2 || !ok(after,before)) return false;
        attachment=id;
        token=tag;
        return true;
    }
    const Data *page(uint64_t id,uint64_t tag,uint64_t n,uint64_t *reply) const {
        if (!reply || !id || id!=attachment || !tag || tag!=token || !n || n>pages || n!=nextPage) return nullptr;
        const auto &data=blocks[n-1];
        reply[0]=PXIeStampAPI;
        reply[1]=attachment;
        reply[2]=token;
        reply[3]=pair(uint32_t(n),pages);
        reply[4]=pair(data.rows[0].atUS,data.rows[count-1].atUS);
        reply[5]=pair(PXIeToneBytes,PXIeACBurstVersion);
        // Two running sums detect a changed payload during copy or replay.
        uint32_t a=0,b=0;
        auto add=[&](uint32_t word) {a+=word;b+=a;};
        for (const auto &f:data.rows) {
            add(f.atUS);add(f.armed);add(f.done);add(f.writes);
            for (auto word:f.raw) add(word);
        }
        reply[6]=pair(a,b);
        return &data;
    }
};
struct Report {
    Burst *burst=nullptr;
    record::Result control;
    Setup setup;
    Data data{};
    uint64_t token=0;
    uint32_t ordinal=0,stage=0,filled=0,switched=0,normal=0;
    uint32_t serialWrites=0,commands=0,delay=0,fifoWrites=0,latchLog=0;
    uint32_t fifoFault=0;
    bool returned=false,healthy=false;
    bool ok() const {
        const auto &r=control;
        if (r.error!=Error::none || !r.attempted || !r.finished || stage!=6 ||
            !returned || !healthy || r.flags!=(record::identified|record::safe|record::healthy|record::restored) ||
            r.afterMask!=65535 || r.stoppedMask!=65535 || r.writes!=72 ||
            (r.oldEvent&~2u) || r.event!=16 || r.finalEvent!=r.oldEvent ||
            serialWrites!=70 || commands!=31 || delay!=waitUS || latchLog!=latches ||
            filled!=count || fifoFault || r.elapsed<delay || r.elapsed>=1000000 ||
            !switched || switched<=data.rows[1].atUS || normal<=data.rows[5].atUS) return false;
        uint32_t last=0,writes=0;
        for (unsigned i=0;i<count;++i) {
            const auto &f=data.rows[i];
            if (f.atUS<last || f.atUS>r.elapsed || (i==2 && f.atUS<switched) ||
                (i==6 && f.atUS<normal) || !(f.armed&3) || !(f.done&2) ||
                (f.writes!=4 && f.writes!=5) || (f.writes==5 && (f.armed&3)!=1)) return false;
            last=f.atUS;
            writes+=f.writes;
        }
        return fifoWrites==writes && (!burst || burst->ok(data.rows[5].atUS,normal));
    }
    bool encode(uint64_t *v,uint64_t entry,unsigned n=PXIeToneWords) const {
        if (!v || !entry || n!=(burst ? PXIeACBurstWords:PXIeToneWords)) return false;
        static_assert(PXIeToneWords==16);
        const auto &r=control;
        v[0]=PXIeStampAPI; v[1]=entry; v[2]=token; v[3]=pair(PXIeToneVersion,ordinal);
        v[4]=pair(stage,filled); v[5]=pair(r.elapsed,delay);
        v[6]=pair(r.reads,r.writes); v[7]=pair(serialWrites,commands);
        v[8]=pair(fifoWrites,latchLog); v[9]=pair(switched,normal);
        v[10]=pair(setup.bias[0],setup.bias[1]); v[11]=pair(setup.cap[0],setup.cap[1]);
        v[12]=pair(r.oldEvent,r.finalEvent); v[13]=pair(r.stoppedMask,r.afterMask);
        v[14]=pair(r.event,r.flags); v[15]=pair(PXIeToneBytes,ok());
        if (burst) {
            v[16]=pair(PXIeACBurstVersion,pages);
            v[17]=pair(burst->frames,burst->writes);
            v[18]=pair(burst->reads,PXIeToneBytes*pages);
            v[19]=pair(burst->at(0).atUS,burst->at(extraFrames-1).atUS);
        }
        return true;
    }
};

template<class PCI,class Timer> struct Probe {
    using Capture=record::Capture<PCI,Timer,true,true,record::Layout::standard,1000,true>;
    Report &s;
    record::Result &r;
    Capture c;
    analog::Serial<Capture> wire;
    bool eventTouched=false,toneOn=false;
    Probe(PCI *pci,uint8_t bar,Timer &timer,Report &report,uint32_t *online):
        s(report),r(s.control),c{pci,bar,timer,r,online},wire{c} {}
    unsigned elapsed() {return uint32_t(c.timer.nowUS()-c.start);}
    static bool idle(analog::Serial<Capture> &w) {
        return w.identity() && w.is(0x21030,0xd3) &&
            w.is(fifo::statusReg,fifoIdle) && w.is(fifo::configReg,0) &&
            w.is(0x20a30,0) && w.is(0x20a34,0);
    }
    bool idle() {return idle(wire);}
    bool read(Frame &row,uint32_t &writes,unsigned sequence) {
        fifo::Record f{};
        f.attempted=f.diagnostic=true;
        f.source=fifo::Source::normal;
        f.sequence=uint16_t(sequence);
        fifo::detail::Reader<PCI,Timer> reader(c.pci,c.bar,c.timer,f,c.online);
        reader.run();
        writes+=f.writes;
        if (reader.disconnected()) c.lost=true;
        if (!f.filled() || f.initial!=fifoIdle || f.final!=fifoIdle ||
            f.previous || f.adc!=0x8e0 || f.pll) {
            s.fifoFault=uint32_t(f.error);
            r.lastOffset=f.offset; r.last=f.last;
            return r.fail(Error::state);
        }
        row.atUS=elapsed();
        row.armed=f.armed; row.done=f.done; row.writes=f.writes;
        __builtin_memcpy(row.raw,f.raw,sizeof row.raw);
        return c.available();
    }
    bool sample() {
        if (s.filled>=count || toneOn!=(s.filled>=2 && s.filled<6) || !idle() ||
            !wire.is(0x2024c,16) || wire.applied!=3 || wire.loadLatch!=10) return r.fail(Error::state);
        if (!read(s.data.rows[s.filled],s.fifoWrites,s.filled+1+(s.burst ? s.burst->frames:0))) return false;
        ++s.filled;
        return true;
    }
    bool acquireBurst(Burst &b) {
        if (!toneOn || wire.applied!=3 || wire.loadLatch!=10 || s.filled!=6 ||
            b.frames || b.reads || b.writes || b.attachment || b.token || b.nextPage!=1)
            return r.fail(Error::context);
        for (auto &block:b.blocks) {
            // Independent read-only identity budget per page. No reset
            // of the original deadline or of the serial write budget.
            record::Result audit{};
            Capture check{c.pci,c.bar,c.timer,audit,c.online};
            check.start=c.start;
            analog::Serial<Capture> status{check};
            for (auto &row:block.rows) {
                if (!c.available() || elapsed()>=800000u) return r.fail(Error::timeout);
                if (!idle(status) || !status.is(0x2024c,16)) {
                    c.lost|=check.lost;
                    r.lastOffset=audit.lastOffset; r.last=audit.last;
                    return r.fail(audit.error==Error::none ? Error::identity:audit.error);
                }
                if (!read(row,b.writes,s.filled+b.frames+1)) return false;
                ++b.frames;
            }
            if (audit.writes || audit.reads!=16*count) return r.fail(Error::budget);
            b.reads+=audit.reads;
        }
        return true;
    }
    bool switchSource(bool on) {
        if (wire.uncertain || toneOn==on || !wire.identity() || !wire.is(0x2024c,16) ||
            !wire.send(analog::selectCommand,on ? source:analog::normalSource)) return false;
        toneOn=on;
        if (!wire.delay(100) || !wire.delay(500)) return false;
        (on ? s.switched:s.normal)=elapsed();
        return true;
    }
    bool once() {
        s.stage=1;
        if (!c.preflight() || !idle()) return false;
        s.stage=2;
        if (!wire.command(2) || !c.put(0x2024c,16)) return false;
        eventTouched=true;
        if (!c.get(0x2024c,r.event) || r.event!=16) return r.fail(Error::mode);
        if (!wire.selectNormal()) return false;
        wire.loadMask=3; wire.loadRange=631;
        for (unsigned i=0;i<2;++i) {
            wire.targets[i]=s.setup.cap[i];
            if (!wire.template heldInput<true>(i,s.setup.bias[i],false)) return false;
        }
        s.stage=3;
        if (!sample() || !sample() || !switchSource(true)) return false;
        s.stage=4;
        while (s.filled<6) if (!sample()) return false;
        if (s.burst && !acquireBurst(*s.burst)) return false;
        s.stage=5;
        if (!switchSource(false) || !sample() || !sample() || !idle()) return false;
        // k7651 confirms the ordinary selector before opening both relays.
        return wire.send(analog::selectCommand,analog::normalSource) && wire.delay(500);
    }
    bool release() {
        // Do not queue more serial commands after an indeterminate transfer.
        // The event latch and PCI command are restored independently.
        if (c.lost || wire.uncertain || !wire.identity()) return false;
        const bool quiet=!toneOn || switchSource(false);
        if (wire.uncertain || c.lost) return false;
        for (unsigned i=0;i<2;++i)
            if ((wire.touched&(1u<<i)) && !wire.template heldInput<true>(i,analog::mid,true)) return false;
        const bool sourceReturned=!wire.selecting || wire.restoreSource();
        return quiet && sourceReturned && !wire.applied && !wire.loadLatch && !wire.touched &&
            !wire.capacitors[0] && !wire.capacitors[1] &&
            wire.offsets[0]==analog::mid && wire.offsets[1]==analog::mid;
    }
    void run(const calibration::Result *cal) {
        if (!r.begin()) return;
        r.finished=true;
        if (!c.pci || !c.online || !cal || !s.setup.resolve(*cal)) {r.fail(Error::context);return;}
        c.start=c.timer.nowUS();
        if (!c.available() || !wire.command(0)) return;
        if (wire.set(2)) {
            const bool success=once();
            if (!success) r.fail(Error::context);
            c.cleaning=true;
            c.cleanupStart=c.timer.nowUS();
            const bool released=eventTouched && release();
            const bool event=eventTouched && !c.lost && wire.command(2) &&
                c.put(0x2024c,r.oldEvent) && c.get(0x2024c,r.finalEvent) && r.finalEvent==r.oldEvent;
            s.returned=released && event;
            s.healthy=s.returned && idle() && c.health();
            if (s.healthy) r.flags|=record::healthy;
            if (!s.healthy) r.fail(Error::cleanup);
        }
        if (wire.set(0)) r.flags|=record::restored;
        else r.fail(Error::restore);
        r.elapsed=elapsed();
        s.serialWrites=wire.writes; s.commands=wire.commands; s.delay=wire.spent; s.latchLog=wire.latchLog;
        if (r.error==Error::none) {
            s.stage=6;
            if (!s.ok()) r.fail(Error::context);
        }
    }
};
} // namespace topaz::tone
