#pragma once
#include "TomicReadback.hpp"
#include "TomicTone.hpp"
#include "TomicLiveRef.hpp"

namespace topaz::tomic {

// The API accepts only one of sixteen fixed positions in the experiment.
// Neither a register address, an offset code nor a gain/phase can be supplied.
struct CorePoint {
    unsigned step=0;
    bool valid() const {return step && step<=PXIeADCMapSteps;}
    unsigned lane() const {return (step-1)/4;}
    unsigned slot() const {return (step-1)%4;}
    int delta() const {return slot()==1 ? 128 : slot()==2 ? -128:0;}
    uint64_t token() const {return valid()?pair(step,PXIeADCMapTag):0;}
    bool accepts(const analog::liveRef::Choice &request) const {
        return valid() && request.valid() && request.test && !request.batch && !request.hold &&
            !request.dual && !request.traverse && !request.io && request.tiles==16 &&
            request.quarter==2 && request.presetKey()==1000 &&
            request.key==pxieInputSetpoint(1000,-16,1-lane()/2,1,PXIeStampAPI);
    }
};

struct CoreData {
    uint64_t header[PXIeADCMapWords]{};
    tone::Frame rows[PXIeADCMapFrames]{};
};
static_assert(PXIeADCMapSteps==16 && PXIeADCMapFrames==4 && PXIeADCMapWords==32 &&
              sizeof(CoreData)==PXIeADCMapBytes && sizeof(CoreData)<=4096);

// Each visit rechecks the factory table and freshly reads all four cores.
// Slots 0 and 3 provide the unchanged controls. No PFI, MITE or trigger
// routing register is changed by this operation. The normal Live acquisition in
// between visits is allowed only after PCI command restoration and readback.
template<class PCI,class Timer> class CoreVisit {
    using IO=ApplyTrim<PCI,Timer>;
    TrimProof p{};
    IO io;
    CorePoint point;
    bool undo;
    struct Wire {
        IO &io;
        bool command(uint32_t word) {
            if (!io.command(word)) return false;
            // Prove selection before even staging the offset value.
            return word>>16!=0x8f || io.is(0x0f,word&0xffff);
        }
        bool status(uint32_t &v) {return io.read(0x11,v);}
        uint64_t nowUS() const {return io.c.timer.nowUS();}
    };
    bool prepare(const calibration::Result *cal,const TrimProof *factory) {
        if (!point.valid() || !factory || !factory->ok() || !cal || !p.resolve(*cal)) return false;
        for (unsigned i=0;i<4;++i) {
            auto &x=p.expected[i];
            if (TrimDelta::compare(x,factory->after[i]) || x.offset<128 || x.offset>895) return false;
        }
        return true;
    }
    bool once(unsigned prior) {
        auto &r=p.control;
        if (!io.c.preflight() || !io.identity() || !io.read(0x0f,p.selected) ||
            p.selected>4 || (undo && prior!=p.selected)) return r.fail(Error::identity);
        if (!io.snapshot(false)) return false;
        TrimSession session;
        const auto lane=point.lane();
        auto shifted=p.expected[lane];
        shifted.offset=unsigned(int(shifted.offset)+point.delta());
        for (unsigned i=0;i<4;++i) {
            const auto expected=(undo && i==lane) ? shifted:p.expected[i];
            if (p.preTrimmer[i]!=7 || TrimDelta::compare(p.before[i],expected))
                return r.fail(Error::status);
            session.current[i]=p.before[i];
        }
        session.trusted=true;
        if (!undo) p.expected[lane]=shifted;
        Wire wire{io};
        const bool changed=session.apply(p.expected,wire);
        p.adjustment=session.evidence();
        if (!changed || !session.matches(p.expected)) return r.fail(Error::serial);
        if (!io.serial.delay(500) || !io.inTime() || !io.snapshot(true)) return false;
        if (!io.command(0x8f0000+p.selected) || !io.is(0x0f,p.selected)) return false;
        p.restoredSelector=true;
        if (!io.identity() || !io.c.health() || !io.inTime()) return r.fail(Error::cleanup);
        r.flags|=record::healthy;
        return true;
    }
    bool checked() const {
        const auto &r=p.control;
        const auto &a=p.adjustment;
        const bool change=point.delta()!=0;
        if (r.error!=Error::none || !r.attempted || !r.finished ||
            r.flags!=(record::identified|record::safe|record::healthy|record::restored) ||
            r.stoppedMask!=65535 || r.afterMask!=65535 || !p.restoredSelector || p.selected>4 ||
            p.beforeMask!=15 || p.afterMask!=15 || a.fault!=TrimSession::Fault::none || a.lane!=4 ||
            a.committed!=(change?1u<<point.lane():0) || a.writes!=(change?4u:0) ||
            (change ? (a.reads<2 || a.reads>TrimSession::maxPolls+1):a.reads!=0) ||
            p.readbacks!=46+unsigned(change)+a.reads || r.writes!=156+11*unsigned(change)+3*a.reads ||
            r.readyPolls<202+12*unsigned(change)+4*a.reads || r.readyPolls>TrimProof::readyLimit ||
            r.reads!=92+r.readyPolls+p.readbacks || r.reads>PXIeStreamMaxReads ||
            r.elapsed<500 || r.elapsed>=TrimProof::deadline) return false;
        for (unsigned i=0;i<4;++i) {
            const unsigned mask=change && i==point.lane() ? TrimDelta::offset:0;
            if (a.mask[i]!=mask || TrimDelta::compare(p.before[i],p.after[i])!=mask ||
                p.preTrimmer[i]!=7 || p.postTrimmer[i]!=7 || TrimDelta::compare(p.expected[i],p.after[i]))
                return false;
        }
        return true;
    }
public:
    CoreVisit(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,CorePoint trial,bool returning):
        io(pci,bar,timer,p,online),point(trial),undo(returning) {}
    const TrimProof &proof() const {return p;}
    bool run(const calibration::Result *cal,const TrimProof *factory,unsigned prior,uint64_t *v) {
        auto &r=p.control;
        if (!r.begin()) return false;
        r.finished=true;
        if (!io.c.pci || !io.c.online || !prepare(cal,factory)) return r.fail(Error::context);
        io.c.start=io.c.timer.nowUS();
        if (!io.inTime() || !io.serial.command(0)) return false;
        if (!io.serial.set(2) || !once(prior)) r.fail(Error::context);
        if (io.serial.set(0)) r.flags|=record::restored;
        else r.fail(Error::restore);
        const auto us=io.c.timer.nowUS()-io.c.start;
        r.elapsed=uint32_t(us);
        if (us>=TrimProof::deadline || !checked()) return r.fail(Error::context);
        v[0]=pair(r.writes,r.reads);
        v[1]=pair(r.elapsed,r.readyPolls);
        v[2]=pair(p.readbacks,p.adjustment.reads);
        v[3]=pair(r.flags,p.selected|(p.adjustment.committed<<4)|(p.beforeMask<<8)|(p.afterMask<<12));
        for (unsigned i=0;i<4;++i) {
            v[4+i]=pair(TrimProof::pack(p.before[i]),TrimProof::pack(p.after[i]));
            v[8+i]=pair(p.preTrimmer[i]|(p.postTrimmer[i]<<16),p.adjustment.mask[i]);
        }
        return true;
    }
};

struct CoreMap {
    enum class Outcome { ok, failed, unsafe };
    CoreData data{};
    CorePoint point{};
    uint32_t stage=0,frames=0,writes=0,fifoFault=0,trimFault=0,failedAt=0;
    bool returned=false;

    template<class PCI,class Timer> bool visit(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,
                                             const calibration::Result *cal,const TrimProof *factory,bool back) {
        CoreVisit<PCI,Timer> op(pci,bar,timer,online,point,back);
        const unsigned prior=uint32_t(data.header[11]>>32)&15;
        if (op.run(cal,factory,prior,data.header+(back?20:8))) return true;
        const auto &r=op.proof().control;
        trimFault=uint32_t(r.error);
        failedAt=r.errorAt;
        return false;
    }
    template<class PCI,class Timer> bool samples(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,bool &lost) {
        record::Result r{};
        using Capture=record::Capture<PCI,Timer,true,true>;
        Capture c{pci,bar,timer,r,online};
        analog::Serial<Capture> wire{c};
        c.start=timer.nowUS();
        if (!c.available() || !wire.command(0)) return false;
        bool ok=wire.set(2) && c.preflight() && wire.identity() && wire.is(0x21030,0xd3) &&
            wire.is(fifo::statusReg,tone::fifoIdle) && wire.is(fifo::configReg,0);
        while (ok && frames<PXIeADCMapFrames) {
            fifo::Record f{};
            f.attempted=f.diagnostic=true;
            f.source=fifo::Source::normal;
            f.sequence=uint16_t(frames+1);
            fifo::detail::Reader<PCI,Timer> reader(pci,bar,timer,f,online);
            reader.run();
            writes+=f.writes;
            if (!f.filled() || f.initial!=tone::fifoIdle || f.final!=tone::fifoIdle ||
                f.previous || f.adc!=0x8e0 || f.pll) {
                fifoFault=uint32_t(f.error);
                failedAt=f.offset;
                lost=reader.disconnected();
                ok=false;
                break;
            }
            auto &row=data.rows[frames++];
            row.atUS=uint32_t(timer.nowUS()-c.start);
            row.armed=f.armed;row.done=f.done;row.writes=f.writes;
            __builtin_memcpy(row.raw,f.raw,sizeof row.raw);
            ok=c.available() && row.atUS<100000;
        }
        ok=ok && wire.identity() && wire.is(fifo::configReg,0) && wire.is(fifo::statusReg,tone::fifoIdle) && c.health();
        lost=lost || c.lost;
        const bool closed=wire.set(0);
        const auto us=timer.nowUS()-c.start;
        data.header[6]=pair(uint32_t(us),r.reads);
        data.header[7]=pair(writes,frames);
        return ok && closed && !lost && us<100000 && frames==4 && r.afterMask==65535 &&
               r.stoppedMask==65535 && r.writes==0 && r.error==Error::none;
    }
    template<class PCI,class Timer,class Arm>
    bool run(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,const calibration::Result *cal,
             const TrimProof *factory,uint64_t entry,const analog::liveRef::Choice &request,Arm arm) {
        if (stage || !entry || !point.accepts(request)) return false;
        stage=1;
        auto h=data.header;
        h[0]=PXIeStampAPI; h[1]=entry; h[2]=point.token(); h[3]=request.token();
        h[4]=pair(PXIeADCMapVersion,PXIeADCMapBytes);
        h[5]=pair(point.lane(),uint32_t(point.delta()));
        if (!visit(pci,bar,timer,online,cal,factory,false)) return false;
        stage=2;
        bool lost=false;
        const bool read=samples(pci,bar,timer,online,lost);
        if (lost) return false;
        auto result=Outcome::failed;
        if (read) {
            stage=3;
            result=arm();
            if (result==Outcome::unsafe) return false;
        }
        // Only a clean idle preflight, including PCI command zero, permits
        // the inverse transfer. Never run serial traffic on a retained DMA.
        stage=4;
        returned=visit(pci,bar,timer,online,cal,factory,true);
        if (!read || result!=Outcome::ok || !returned) return false;
        stage=5;
        return true;
    }
};
} // namespace topaz::tomic
