#pragma once
#include "TomicInput.hpp"
#include "../../Shared/Headers/ModuleRoute.h"
#include "../../Shared/Headers/RollingRing.h"

namespace topaz::analog::liveRef {
struct HeldInput {
    static constexpr bool paired=false;
    const PXIeLiveRefControl *control=nullptr;
    template<class Run> bool acquire(Run &t) {
        return control && t.out.longLive() && t.out.heldReference && t.observe();
    }
    template<class Run> bool sample(Run &t) {
        // Never discard a pending tail or an event to honour a stop.
        t.out.cancelled=t.b.r.state==5 && PXIeLiveRefCancelled(control);
        return true;
    }
};
static_assert(PXIeLiveRefHoldUS%PXIeLiveRefPeriodUS==0);
static_assert(uint64_t(PXIeLiveRefStrideLimit)*PXIeCrossStride>(PXIeLiveRefHoldUS+20000ull)*10000);
}
namespace topaz::dma::link {
// Only the pre-master wait may grow. The transfer, STOP and cleanup
// watchdogs are identical to the short passive path.
template<class P,class T>
inline constexpr uint32_t prepareLimitUS<analog::passive::Transfer<P,T,analog::liveRef::HeldInput,1>> =
    PXIeLiveRefHoldUS+500000u;
}

// A single physical analog reference per method. The host may ask again
// only after STOP, timestamp validation, the witnessed read and PCI restore.
// No host address, free-form seek, trigger pulse, timeout or register value.
namespace topaz::analog::liveRef {
namespace fast=fullRate;
using dma::pair;
using Result=passive::SlotOutcome<1>;
using Reader=fast::SlotReader<1>;
using Page=fast::Page;
constexpr unsigned tile=PXIeLiveRefTile, limit=PXIeLiveRefLimit*tile;
constexpr unsigned words=PXIeLiveRefWords, overlap=PXIeStreamOverlap/8;
static_assert(sizeof(Page)>=(words+limit)*8 && words==32 && tile==2048);
static_assert(Reader::span==2u*PXIeCrossStride && overlap==32);

struct Choice {
    uint32_t ordinal=0,key=0,tiles=0;
    bool test=false,hold=false;
    uint64_t token() const {
        return hold ? (test ? 0:PXIeLiveRefHold(ordinal,key,tiles)):PXIeLiveRefRequest(ordinal,key,tiles,test);
    }
    bool valid() const {
        PXIeSenseChoice p{};
        if (!token() || !pxieInputLevel(key,1000,&p) || p.input>1 || p.rising>1 ||
            p.levelUV%2500 || p.levelUV< -250000 || p.levelUV>250000 ||
            key!=pxieInputSetpoint(1000,p.levelUV/2500,p.input,p.rising,PXIeStampAPI)) return false;
        return !test || p.levelUV==(p.rising?-40000:40000);
    }
};

struct Journal {
    uint32_t ordinal=0;
    bool pending=false;
    uint64_t lastReference=0;
    record::Handoff stopped{};
    bool select(uint64_t value,bool test,Choice &choice) const {
        Choice c{uint32_t(value>>16),uint32_t(value&65535u),uint32_t((value>>48)&31u),test,
                 (value>>56)==0x54};
        if (!value || c.token()!=value || !c.valid() || c.ordinal!=ordinal+1 ||
            (pending && (!ordinal || !stopped.fromRef ||
             !stopped.matches(stopped.raw,stopped.records)))) return false;
        choice=c;
        return true;
    }
    bool permits(uint64_t op) const {
        return !pending || op==PXIeLiveRef || op==PXIeLiveRefSelfTest ||
            op==PXIeTopazQuery || op==PXIeTopazRecheck || op==PXIeAnalogQuery ||
            op==PXIeAnalogPage || op==PXIeTrimQuery || op==PXIeCalibrationQuery ||
            (op>=PXIeCalibrationFirst && op<PXIeCalibrationFirst+PXIeCalibrationPages) ||
            PXIeRollingDivisor(op);
    }
};

// A diagnostic requires a different selector AND a different ticket. Only
// the selected input moves. Check state 5 and an empty event counter before
// moving back to the calibrated centre. A normal arm has no step code.
struct DisconnectedStep {
    static constexpr bool paired=false;
    template<class Run> bool acquire(Run &t) {
        auto &e=t.b.e;
        if (e.channel>1 || e.profile.key()!=1000 || e.profile.loadMask || e.profile.acMask ||
            e.selection!=pxieInputSetpoint(1000,e.rising?-16:16,e.channel,e.rising,PXIeStampAPI) ||
            !t.b.serial.identity(analogClock)) return false;
        const unsigned other=e.profile.bias[e.channel][e.rising?down:up];
        const unsigned mid=e.profile.bias[e.channel][center];
        if (other<8192 || other>57344 || (e.rising?other+500>=mid:mid+500>=other) ||
            !t.b.bias(e.channel,!e.rising)) return false;
        t.out.testBefore=other;
        return t.observe();
    }
    template<class Run> bool sample(Run &t) {
        auto &s=t.out;
        auto &b=t.b;
        auto &c=b.c;
        auto &e=b.e;
        if (s.testUS) return b.r.state==10 || b.r.state==6 || b.r.state==5;
        if (b.r.state==3) return true;
        uint32_t status=0;
        uint64_t n=0;
        if (b.r.state!=5 || !b.serial.command(2) || !b.serial.identity(analogClock) ||
            !c.counts(s.testCursor,n) || n || s.testCursor<64 || s.testCursor%8 ||
            !c.get(0x201f8,status) || !record::inputMatches(status,0) ||
            b.serial.offsets[e.channel]!=s.testBefore) return false;
        const auto elapsed=c.timer.nowUS()-b.epoch;
        if (!elapsed || elapsed>=9000) return false;
        s.testUS=uint32_t(elapsed);
        return b.serial.input(e.channel,e.profile.bias[e.channel][center],latch,2) &&
            b.serial.identity(analogClock) && b.serial.offsets[e.channel]==e.profile.bias[e.channel][center];
    }
};

// Allocated off the DriverKit stack. Only copy to client memory after the
// event proof, witness, each seam, and the entire last DMA have passed.
struct Sweep {
    Choice choice{};
    Result result{};
    fast::Segmented<1,true> index{};
    Reader reader{};
    fast::Frame frame{};
    uint64_t header[words]{}, samples[limit]{};
    uint32_t stage=0, maximumUS=0;
    fast::Controller::LastRead last{};
    bool hit() const {return result.status==passive::Status::recorded;}
    bool start(const Journal &book,uint64_t rollingStop,Choice c) {
        if (stage || !c.valid() || !book.select(c.token(),c.test,choice)) return false;
        auto &h=result.frontend.edge.control.handoff;
        if (book.pending) h=book.stopped;
        else if (rollingStop) h={rollingStop,0,false};
        result.liveReference=true;
        result.heldReference=c.hold;
        result.wait.window=choice.test ? 0:2;
        stage=1;
        return true;
    }
    template<class Ref,class PCI,class Timer,class Backend>
    void arm(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,
             const calibration::Result *cal,const analog::Sweep *prior,Backend &backend,Ref input={}) {
        if (stage!=1) return;
        stage=2;
        passive::Transfer<PCI,Timer,Ref,1> capture(pci,bar,timer,online,result);
        capture.reference=input;
        capture.run(cal,prior,choice.key,backend);
        if (capture.b.c.available() && capture.b.serial.command(0) &&
            result.tested()==choice.test && (hit() || result.status==passive::Status::expired)) stage=3;
    }
    template<class PCI,class Timer,class Backend>
    void acquire(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,const calibration::Result *cal,
                 const analog::Sweep *prior,Backend &backend,const PXIeLiveRefControl *control=nullptr) {
        if (choice.hold!=(control!=nullptr)) return;
        if (choice.hold) arm<HeldInput>(pci,bar,timer,online,cal,prior,backend,HeldInput{control});
        else if (choice.test) arm<DisconnectedStep>(pci,bar,timer,online,cal,prior,backend);
        else arm<passive::LocalInput>(pci,bar,timer,online,cal,prior,backend);
    }
    bool check(const Journal &book) {
        const auto &e=result.frontend.edge;
        const auto &r=e.control;
        const auto &d=result.timing;
        if (stage!=3 || book.ordinal+1!=choice.ordinal || e.profile.key()!=1000 ||
            e.selection!=choice.key || e.profile.acMask || e.profile.loadMask ||
            !record::inputMatches(r.status,0) || !record::inputMatches(result.latchedStatus,0) ||
            !idleReceiver(e.after) || e.active.output || e.after.output || r.emitted ||
            r.afterRaw>=result.cursorBound() || r.afterRecords>1) return false;
        if (hit()) {
            if (!result.received() || !index.parseLive(d.events,d.changed,e.bounds,result.wait.window,nullptr,choice.hold)) return false;
            const auto &a=*index.at(0);
            if ((book.lastReference && (a.start<=book.lastReference ||
                 a.start-book.lastReference<PXIeCrossPostTicks)) ||
                (choice.test && result.testCursor>(a.reference-a.start)*64)) return false;
            reader.rearmed=d.liveHandoff;
        } else if (choice.test || !result.noTransfer() || r.records || r.afterRecords ||
                   r.state!=5 || (r.seen&~0x28u)) return false;
        stage=4;
        return true;
    }
    template<class Run> bool read(Run run) {
        if (stage!=4) return false;
        if (!hit()) {stage=7;return true;}
        const auto &a=*index.at(0);
        const unsigned n=choice.tiles*tile;
        const uint64_t middle=a.first+a.origin.before();
        if (middle<n/2 || n>limit || n<tile) return false;
        const uint64_t first=middle-n/2, base=first/16*16;
        const unsigned skip=unsigned(first-base);
        const uint64_t anchor=middle/16*16-tile/2;
        fast::Controller::WaveBuffers<1> buffers;
        auto get=[&](auto tag,unsigned slot,unsigned seek,bool resume) {
            last.requested(slot,seek);
            auto fetch=[&](auto &w) {
                const bool ok=run(w);
                last.remember(w);
                if (maximumUS<w.bus.masterUS) maximumUS=w.bus.masterUS;
                return ok;
            };
            return buffers.read(tag,slot,seek,resume,fetch);
        };
        stage=5;
        if (!reader.focus<Reader::Witness>(a,anchor*8,frame,get)) return false;
        constexpr unsigned step=PXIeStreamBlockBytes/8, length=fast::shortSize/8;
        static_assert(step+overlap==fast::longSize/8 && length==tile+overlap);
        uint64_t *witness=scratch;
        __builtin_memcpy(witness,frame.data,fast::shortSize);
        stage=6;
        unsigned matched=0,delivered=0;
        for (unsigned j=0;j<n;j+=step) {
            const auto where=base+j;
            if (!reader.focus<Reader::Deep>(a,where*8,frame,get)) return false;
            if (j && __builtin_memcmp(tail,frame.data,overlap*8)) return false;
            __builtin_memcpy(tail,frame.data+step,overlap*8);
            const unsigned keep=n-j<step?n-j:step;
            const unsigned offset=j ? 0:skip;
            const unsigned end=j+keep==n?keep+skip:keep;
            if (offset>=end || end>step+overlap || delivered+end-offset>n) return false;
            __builtin_memcpy(samples+delivered,frame.data+offset,(end-offset)*8);
            delivered+=end-offset;
            // The witness may straddle a pair of long reads.
            const auto next=anchor+matched;
            if (matched<length && next<where+step+overlap) {
                if (next<where) return false;
                const auto available=unsigned(where+step+overlap-next);
                const auto take=available<length-matched?available:length-matched;
                if (__builtin_memcmp(witness+matched,frame.data+unsigned(next-where),take*8)) return false;
                matched+=take;
            }
        }
        if (delivered!=n || matched!=length || !maximumUS || reader.transfers!=last.number) return false;
        stage=7;
        return true;
    }
    bool finish(Journal &book,uint64_t id,Page &page,uint64_t *reply) {
        if (stage!=7 || !id || !reply || book.ordinal+1!=choice.ordinal) return false;
        const auto &e=result.frontend.edge;
        const auto &r=e.control;
        const auto &d=result.timing;
        const auto &p=e.profile;
        const auto n=hit()?choice.tiles*tile:0;
        header[0]=pair(PXIeLiveRefSignature,PXIeLiveRefVersion);
        header[1]=id;
        header[2]=choice.token();
        header[3]=pair(n,reader.transfers);
        header[4]=pair(result.doneUS,r.elapsed);
        header[5]=pair(packed(p.low[e.channel],p.high[e.channel]),packed(p.bias[0][center],p.bias[1][center]));
        header[6]=pair(packed(e.bounds.minCode,e.bounds.maxCode),r.flags);
        header[7]=pair(r.state,r.finalState);
        header[8]=pair(r.status,r.seen);
        header[9]=pair(e.before.input,e.active.input);
        header[10]=pair(e.after.input,e.clockAfter);
        header[11]=pair(d.observed,d.preArmCredit);
        header[12]=pair(r.polls,maximumUS);
        header[13]=r.afterRaw;
        header[14]=book.lastReference;
        header[15]=hit()?index.at(0)->reference:0;
        if (hit()) for (unsigned i=0;i<5;++i) header[16+i]=d.events[i];
        header[21]=choice.hold ? uint64_t(result.cancelled):result.testCursor;
        header[22]=pair(result.testUS,result.testBefore);
        header[23]=pair(r.ratio,d.zeroCreditChecks);
        header[24]=r.initialRaw;
        header[25]=r.initialRecords;
        header[26]=pair(e.clockBefore,e.clockActive);
        header[27]=pair(e.commands,e.serialWrites);
        header[28]=pair(result.armUS,r.emitted);
        header[29]=r.raw;
        header[30]=pair(uint32_t(r.afterRecords),result.latchProof);
        header[31]=pair(d.bus.masterUS,e.waitUS);
        page.clear();
        auto *dst=reinterpret_cast<unsigned char *>(&page);
        if (n) __builtin_memcpy(dst+sizeof header,samples,n*8);
        __builtin_memcpy(dst,header,sizeof header);
        __builtin_memcpy(reply,header,sizeof(uint64_t)*16);
        book.ordinal=choice.ordinal;
        book.pending=true;
        book.stopped={r.afterRaw,r.afterRecords,false,true};
        if (hit()) book.lastReference=header[15];
        stage=8;
        return true;
    }
    uint64_t scratch[fast::shortSize/8]{},tail[overlap]{};
};
} // namespace topaz::analog::liveRef
