#pragma once
#include "TomicRecordGroup.hpp"
#include "../DMA/DMAChannel.hpp"
#include "../../Shared/Headers/RecordRing.h"

// Hardware multi-record acquisition with concurrent DMA streaming.
//
// One ARM requests up to PXIeRecordRingRun records. The FPGA closes a record,
// moves to the next onboard slot and waits for the next trigger on its own.
// Meanwhile engine 2 delivers the timestamp words of every record, and
// engine 1 reads closed slots one at a time. The slots are reused in a
// circle, so a record is valid only while the writer has not come back to
// its slot (NI k1176). This is checked before and after each read.
//
// The front end, the DMA window and bus mastering are set up once per
// request and returned once. The host selects one of two buffer policies:
//   Circular: software arms again after the last record of a run.
//   Fill: one run with at most one record per slot. The FPGA stops by
//   itself, nothing is overwritten, and every record is delivered.
// No host address, register value, seek or credit is accepted.
namespace topaz::analog::multi {
namespace link=dma::link;
namespace payload=dma::payload;
using dma::pair;
using record::LiveDepth;
using record::SlotRing;
constexpr uint64_t valueMask=(uint64_t(1)<<61)-1;
constexpr unsigned maxRun=PXIeRecordRingRun;
constexpr unsigned witnessBytes=PXIeWaveBytes;
// The timestamp grant stays below the grant of one long waveform read.
static_assert((maxRun*5+1)*8<=PXIeBulkWindowBytes && PXIeBulkWindowBytes<=PXIeBulkHeadBytes);
static_assert((uint64_t(PXIeRecordRingMiB)<<20)/PXIeRecordRingShortSpan<=maxRun);
static_assert(PXIeStreamWindowBytes>witnessBytes);

// An explicit, isolated two-record reference. As with the ordinary
// one-input mode, no pin, low impedance or clock change is available.
inline bool referenceAllowed(const liveRef::Choice &c,uint32_t policy,uint32_t limit) {
    return c.oneRecord && c.recordInput() && !c.resident && !c.compactGroup && !c.dual && !c.holdoff &&
        c.tiles==16 && c.quarter==2 && c.divider==1 &&
        c.key==pxieInputSetpoint(1000,50,c.oneInput()-1,1,PXIeStampAPI) &&
        policy==PXIeRecordRingFill && limit==PXIeQuadReferenceRecords;
}

struct Geometry {
    LiveDepth depth{};
    SlotRing board{};
    uint32_t points=0,capacity=0;
    uint32_t role=0;
    bool grouped=false;
    record::Holdoff spacing{};
    constexpr uint32_t frameBytes() const {return depth.resident ? PXIeBulkWindowBytes:depth.transfer()*8;}
    constexpr uint32_t visibleBytes() const {return points*4;}
    constexpr uint32_t extent() const {return depth.tiles==1 ? PXIeWaveBufferBytes:PXIeBulkBufferBytes;}
    static uint32_t length(const liveRef::Choice &c) {
        return (c.resident ? c.residentGroups:c.depth().groups())*2;
    }
    bool make(const liveRef::Choice &c) {
        return make(c,c.groupInput() ? PXIeRecordGroupCount(length(c),c.dual):
                        PXIeRecordRingTotal(length(c),PXIeRecordRingCircular,0));
    }
    bool make(const liveRef::Choice &c,uint32_t total) {
        grouped=c.groupInput();
        if (!c.quarter || (!grouped && (!c.recordInput() || c.dual || c.holdoff))) return false;
        role=pxieLiveBusRole(c.io);
        if (grouped && total!=PXIeRecordGroupCount(length(c),c.dual)) return false;
        // The listener takes REF directly. Only the source comparator
        // must ignore edges within the programmed interval.
        spacing={grouped && total==2 && role!=PXIeLiveBusListener ? c.holdoff:0u};
        if (!spacing.valid(2,2)) return false;
        depth=c.depth();
        if (!depth.valid() || !depth.enabled()) return false;
        points=length(c);
        capacity=PXIeRecordRingCapacity(points);
        const uint32_t span=PXIeRecordRingSpan(points);
        if (!capacity || !span || total>maxRun) return false;
        board={span,PXIeRecordRingSlots(points),total};
        if (depth.resident) return board.valid() && PXIeRecordRingPaged(points) && visibleBytes()+PXIeRecordGuard*4==span &&
            total<=PXIeRecordRingTotal(points,PXIeRecordRingCircular,0) &&
            frameBytes()<=PXIeRecordRingPacketBytes && capacity*PXIeRecordRingPacketBytes==PXIeRecordRingDataBytes;
        // Room for the frame and one whole transfer on both sides of it,
        // even if a wrap inside the slot needs two overlapping reads.
        return board.valid() && 3u*frameBytes()+2048u<=span && visibleBytes()==points*4 &&
            capacity<=PXIeRecordRingReceipts && uint64_t(capacity)*points*4<=PXIeRecordRingDataBytes;
    }
};

// The only extension to the regular REF request is a number of points.
// The route and the signed comparator request have already been decoded.
inline bool selectDepth(liveRef::Choice &choice,uint64_t points) {
    if (choice.resident || points>UINT32_MAX || !PXIeRecordRingPaged(uint32_t(points)) || choice.tiles!=4) return false;
    choice.resident=true;
    choice.residentGroups=uint32_t(points/2);
    return choice.groupInput() || choice.recordInput();
}

// NI k8844 stores each timestamp word by the occurrence of its tag. The
// START of the next record can arrive before the STOP of the current one.
struct Timeline {
    enum Column : unsigned { start,reference,sync,phase,stop,columns };
    uint64_t row[maxRun][columns]{};
    uint32_t seen[columns]{},total=0;
    bool digital=false;
    void begin(uint32_t records,bool pins) {
        total=records;
        digital=pins;
        for (auto &n:seen) n=0;
    }
    bool add(uint64_t word) {
        const unsigned tag=unsigned(word>>61);
        const unsigned k=tag==2 ? start:tag==3 ? reference:tag==7 ? sync:tag==5 && !digital ? phase:
            tag==4 ? stop:columns;
        if (k==columns || !(word&valueMask) || total>maxRun) return false;
        const auto j=seen[k];
        if (j>=total) return false;
        if (k==start) {
            if (seen[reference]<j || seen[sync]<j || (!digital && seen[phase]<j)) return false;
        } else if (k==stop ? seen[reference]<=j:seen[start]<=j) return false;
        row[j][k]=word;
        ++seen[k];
        return true;
    }
    uint32_t complete() const {
        uint32_t n=seen[stop];
        for (unsigned k=start;k<stop;++k) if (!(digital && k==phase) && seen[k]<n) n=seen[k];
        return n;
    }
    uint64_t at(uint32_t record,Column k) const {return row[record][k]&valueMask;}
};

// The arithmetic of fullRate::Record::checkPlan and Request::build, with a
// slot span known only at run time and no limit on the time to a trigger.
struct Plan {
    enum class Issue : uint32_t {none,reference,phase,bounds,lead,trail,center,window};
    uint64_t begin=0,written=0;
    uint32_t skip=0,parts=0,witnessAt=0;
    fullRate::Slice part[2]{};

    static bool split(uint32_t span,uint64_t start,uint32_t size,uint64_t written,
                      fullRate::Slice (&out)[2],uint32_t &parts) {
        if (!size || size>=span || start%128 || size%128 || written%64 ||
            start>written || size>written-start || written-start>span) return false;
        const uint32_t pos=uint32_t(start%span),before=span-pos;
        if (size<=before) {
            parts=1;
            out[0]={pos,0,size};
            return true;
        }
        // Two whole transfers inside the slot. Both must be retained,
        // including the bytes that are thrown away.
        const uint32_t after=size-before;
        if (start<after || written-start>span-after || written-start-before<size) return false;
        parts=2;
        out[0]={span-size,after,before};
        out[1]={0,0,after};
        return true;
    }
    Issue build(const Geometry &g,const uint64_t (&row)[Timeline::columns],bool digital,uint64_t previous,PXIeTomicTDC t,
                uint64_t precedingTrail=UINT64_MAX) {
        using T=Timeline;
        const auto &d=g.depth;
        const uint64_t a=row[T::start]&valueMask,ref=row[T::reference]&valueMask,fine=row[T::phase]&valueMask;
        const auto minimum=precedingTrail==UINT64_MAX ? d.trail():precedingTrail;
        if (!a || ref<=a || ref!=(row[T::sync]&valueMask) ||
            (previous && (a<=previous || a-previous<minimum))) return Issue::reference;
        const uint64_t dt=ref-a;
        if (dt<d.lead() || dt>=(uint64_t(1)<<49)) return Issue::lead;
        // STOP counts 64-byte blocks. Compare its low 32 bits, because
        // a wait of more than 27 s was never recorded with this hardware.
        const uint64_t expected=(dt+d.trail())/d.divider,stopped=row[T::stop]&valueMask;
        const uint64_t late=stopped<=UINT32_MAX ? uint64_t(uint32_t(stopped-expected)):stopped-expected;
        if (late>8) return Issue::trail;
        uint64_t center=dt*8/d.divider;
        if (!digital) {
            if (!pxieTriggeredReferenceOK(fine,ref,d.divider)) return Issue::phase;
            if (t.minCode<60 || t.maxCode>200 || t.minCode>=t.maxCode) return Issue::bounds;
            const uint32_t raw=uint32_t(fine&255),scale=t.maxCode-t.minCode;
            const uint32_t clipped=(raw<t.minCode ? t.minCode:raw>t.maxCode ? t.maxCode:raw)-t.minCode;
            center=((dt*16+((fine>>8)&15))*scale-clipped)/(2*uint64_t(scale)*d.divider);
        }
        written=(expected+late)*64;
        if (d.resident) {
            // On an odd STOP the last half-line can repeat the 64 bytes
            // 1 KiB earlier. A preceding half-line can be padded too.
            // Center on REF, keeping both of them outside the payload.
            const uint64_t span=g.board.span;
            if (written<span || center<d.residentBefore() || center>=written/8) return Issue::window;
            const uint64_t first=(written+127)/128*128-span;
            begin=(center-d.residentBefore())*8;
            if (begin<first || begin+g.visibleBytes()+256> written) return Issue::center;
            skip=uint32_t(begin%span)/8;
            witnessAt=uint32_t(center*8%span)/128*128;
            return Issue::none;
        }
        // A trigger at the first permitted tick, moved back by its fine
        // phase, can fall one group before the programmed lead. The frame
        // still has a whole transfer in front of it.
        if (center+1<d.before()) return Issue::center;
        const uint64_t first=center-d.visibleBefore(),aligned=first/16*16;
        skip=uint32_t(first-aligned);
        begin=aligned*8;
        return split(g.board.span,begin,g.frameBytes(),written,part,parts) ? Issue::none:Issue::window;
    }
};

// Read one full slot without ever placing its size in a DMA descriptor.
// One window per pass through stream(), including a separate short read
// of the line at REF. Only the next overlap and that line live here.
struct Pages {
    static constexpr uint32_t size=PXIeBulkWindowBytes,align=128,check=384;
    uint32_t index=0,count=0,covered=0,length=0,anchor=0;
    uint64_t observed=0;
    bool matched=false;
    uint8_t tail[check]{},witness[align]{};

    void start(uint32_t span,uint32_t at,uint64_t when) {
        index=covered=0;
        count=(span-PXIeStreamOverlap+PXIeBulkBlockBytes-1)/PXIeBulkBlockBytes;
        length=span;
        anchor=at;
        observed=when;
        matched=false;
    }
    uint32_t position(uint32_t page) const {
        if (!page) {
            const uint32_t at=anchor>witnessBytes/2 ? anchor-witnessBytes/2:0;
            return at>length-witnessBytes ? length-witnessBytes:at;
        }
        return uint32_t(uint64_t(page-1)*((length-size)/align)/(count-1))*align;
    }
    bool checkPage(const uint8_t *data,uint32_t at) {
        if (!data || index>count || at%align || at!=position(index)) return false;
        if (!index) {
            if (anchor<at || anchor+align>at+witnessBytes) return false;
            __builtin_memcpy(witness,data+(anchor-at),align);
        } else {
            const uint32_t end=at+size;
            if (end>length || end<=covered || at>covered) return false;
            const uint32_t shared=covered-at;
            if (index==1 ? shared!=0:(shared<PXIeStreamOverlap || shared>=size ||
                __builtin_memcmp(tail,data,shared<check ? shared:check))) return false;
            if (anchor>=covered && anchor<end) {
                if (matched || anchor+align>end || __builtin_memcmp(witness,data+(anchor-at),align)) return false;
                matched=true;
            }
            if (index<count) {
                const uint32_t next=position(index+1);
                if (next<=at || next+PXIeStreamOverlap>end) return false;
                const uint32_t n=end-next;
                __builtin_memcpy(tail,data+(next-at),n<check ? n:check);
            } else if (end!=length || !matched) return false;
            covered=end;
        }
        ++index;
        return true;
    }
};
static_assert(Pages::size<=PXIeRecordRingPacketBytes && witnessBytes%256==0);

enum class Fault : uint32_t {
    none,context,buffers,command,identity,isolate,select,front,window,master,stream,link,grant,
    layout,arm,state,status,count,event,late,plan,seek,transfer,payload,witness,host,offline,
    stop,drain,halt,quiet,erase,revert,neutral,release,restore,unmap,
    routing,gate,spacing,fixture
};
enum class Step : uint32_t {start,buffers,open,arm,stream,stop,close,final};
enum class End : uint32_t {none,cancelled,abandoned,exhausted,failed,full};

struct Report {
    enum Proof : uint32_t {
        stopped=1,quiet=2,masterOff=4,erased=8,idle=16,reverted=32,neutral=64,
        routes=128,frontend=256,decodeOff=512,unmapped=1024
    };
    static constexpr uint32_t proof=(unmapped<<1)-1;
    static_assert(proof==PXIeRecordRingIdleProof);
    bool attempted=false,finished=false,retained=false,committed=false,filling=false;
    bool reference=false,referenceSelected=false,referenceReleased=false;
    uint64_t referenceAt=0;
    sense::Report front{};
    Geometry geometry{};
    Fault fault=Fault::none;
    Step step=Step::start,failedStep=Step::start;
    End end=End::none;
    uint32_t faultAt=0,faultValue=0,detail=0,flags=0;
    PXIeRecordRingStatus totals{};
    uint64_t lastReference=0,lastTrailTicks=0;
    record::Handoff stoppedCount{};
    uint64_t reads=0,writes=0,elapsedUS=0;
    uint32_t transfers=0,witnesses=0,wraps=0,maximumDMA=0,maximumBacklog=0,seekWaits=0,status=0;
    Timeline timeline{};
    bool restored() const {return attempted && finished && !retained && flags==proof;}
    bool ok() const {return restored() && fault==Fault::none && end!=End::none && end!=End::failed;}
    bool stoppedBeforeArm() const {
        return ok() && end==End::cancelled && !totals.runs && !totals.triggers && !totals.published &&
            !totals.overwritten && !totals.discarded;
    }
};

template<class PCI,class Timer,class Waves,class Events>
class Session {
    using Receiver=Detect<PCI,Timer,record::Layout::shared,1>;
    using Capture=typename Receiver::Capture;
    Report &out;
    Receiver b;
    Capture &c;
    record::Result &r;
    dma::Channel<Capture,1> wave;
    dma::Channel<Capture,2> stamp;
    Waves &waves;
    Events &events;
    uint8_t *ring;
    const PXIeLiveRefControl *control;
    const PXIeRecordRingControl *host;
    PXIeRecordRingHeader *header;
    // Counters of the current ARM.
    uint32_t total=0,next=0,done=0,parsed=0,prefix=0,granted=0,runFirst=0;
    // The acquisition engine has acknowledged STOP. Keep the two DMA
    // engines available until the last intact record has reached the host.
    bool sealed=false;
    uint64_t armedAt=0,latchedAt=0,stuckAt=0,lateAt=0,base=0,previous=0;
    // First sight of the last requested record. The FPGA takes no trigger
    // after it, so this time does not count as armed.
    uint64_t completeAt=0;
    uint32_t sequence=0,packets=0,runs=0,pulse=0;
    uint64_t pulseAt=0,closedAt=0,stateSince=0;
    uint32_t lastState=0;
    Pages pages{};
    RecordGroup group{};
    bool windowed=false,gated=false,mastered=false,entered=false,configured=false,readout=false,fresh=false;

    bool online() const {return !c.lost && __atomic_load_n(c.online,__ATOMIC_ACQUIRE);}
    // Bus addresses never leave the driver, not even as a failure value.
    bool fail(Fault f,uint32_t detail=0) {
        if (out.fault!=Fault::none) return false;
        out.fault=f;
        out.failedStep=out.step;
        out.faultAt=r.lastOffset;
        const uint32_t at=r.lastOffset&~0x300u;
        const bool secret=at==0x2038 || at==0x203c || at==0x2048 || at==0x204c;
        out.faultValue=secret ? 0:r.last;
        out.detail=detail;
        return false;
    }
    // Every step keeps the original per-operation register budget and
    // deadline. A long acquisition only repeats it, it never extends it.
    void renew() {
        out.reads+=r.reads;
        out.writes+=r.writes;
        r.reads=r.writes=0;
        c.start=c.timer.nowUS();
    }
    bool mode(uint32_t value) {
        uint32_t v=0;
        return c.put(0xa4,value) && c.get(0xa4,v) && v==value;
    }
    bool allStopped() {
        for (unsigned i=0;i<16;++i) {
            uint32_t v=0;
            if (!c.get(0x2058+i*256,v) || (v&3)!=2 ||
                !c.get(0x2054+i*256,v) || (v&link::controlMask)!=2) return false;
        }
        return true;
    }

    bool open() {
        auto &s=b.serial;
        out.step=Step::open;
        renew();
        dma::Report shot{};
        if (dma::snapshot(c.pci,c.bar,c.timer,c.start,shot,c.online)!=dma::Error::none) {
            r.lastOffset=shot.lastOffset; r.last=shot.last;
            if (shot.error==dma::Error::disconnected) c.lost=true;
            return fail(Fault::identity,uint32_t(shot.error));
        }
        if (const auto issues=link::idleIssues(shot,r.rearmed)) return fail(Fault::identity,issues<<8);
        for (unsigned i=0;i<16;++i)
            if (!c.put(0x2054+i*256,1) || !c.put(0x2058+i*256,2) || !c.put(0x2054+i*256,2)) return fail(Fault::isolate);
        if (!allStopped()) return fail(Fault::isolate);
        if (!wave.select() || !stamp.select()) return fail(Fault::select);
        entered=true;
        c.board=out.geometry.board;
        const bool ready=sense::prepare(b,{},out.geometry.spacing,false,2,nullptr,out.geometry.depth,out.reference);
        configured=(r.flags&record::memory)!=0;
        if (!ready) return fail(Fault::front,uint32_t(r.error));
        if (b.e.profile.loadMask && (!c.get(0x201f8,out.status) ||
            !record::inputMatches(out.status,b.e.profile.loadMask))) return fail(Fault::status,out.status);
        if (!out.reference && !b.e.active.route && !b.e.fixedSelection()) return fail(Fault::front,uint32_t(record::Error::mode));
        if (out.reference) {
            if (s.sourceBase!=toneSource || !s.selecting || s.uncertain || s.touched!=3 || s.loadMask ||
                s.loadAC || !s.identity() || !s.is(0x2024c,16)) return fail(Fault::front);
            out.referenceSelected=true;
            out.referenceAt=c.timer.nowUS();
        }
        if (!group.open(b)) return fail(Fault::routing);
        uint32_t v=0;
        renew();
        if (!c.get(0xa4,v) || v!=link::originalMode) return fail(Fault::window);
        windowed=true;
        if (!mode(link::modeMA) || !mode(link::modeLA)) return fail(Fault::window);
        gated=true;
        if (!mode(link::ioMaster)) return fail(Fault::window);
        mastered=true;
        return s.set(6) || fail(Fault::master);
    }

    bool rearm() {
        // The memory section was already repeated with idle channels.
        if (!c.put(0x20420,0x08000000|c.rateWord()) ||
            !c.waitFor(0x20420,1u<<27,0,r.ratio,r.configPolls,record::Error::decimation,true) ||
            r.ratio!=c.rateWord() || !c.put(0x21098,16) || !c.put(0x202a0,total) || !c.put(0x202a4,0)) return false;
        c.pending=true;
        return c.put(0x20184,1) && c.put(0x20184,8);
    }
    bool beginRun() {
        const auto &g=out.geometry;
        const unsigned words=out.timeline.digital ? 4:5;
        out.step=Step::arm;
        renew();
        total=g.board.total;
        next=done=parsed=prefix=0;
        pages.index=lastState=0;
        __atomic_store_n(&header->progress,uint64_t(0),__ATOMIC_RELEASE);
        stuckAt=lateAt=completeAt=0;
        sealed=fresh=false;
        runFirst=sequence;
        granted=(total*words+1)*8;
        out.timeline.begin(total,out.timeline.digital);
        if (runs && !c.layoutMemory(g.board.span,g.board.span*g.board.slots)) return fail(Fault::layout);
        payload::fill(stamp.data(),granted);
        if (!stamp.prime()) return fail(Fault::stream);
        if (!stamp.start()) return fail(Fault::link);
        if (!stamp.open(granted,false)) return fail(Fault::grant);
        uint64_t early=0;
        if (!stamp.transferred(early) || early>8 || early%8) return fail(Fault::grant,uint32_t(early));
        prefix=parsed=uint32_t(early/8);
        if (!(runs ? rearm():c.arm())) return fail(Fault::arm,uint32_t(r.error));
        armedAt=c.timer.nowUS();
        if (!group.armed(armedAt)) return fail(Fault::gate);
        if (runs) out.totals.gapUS+=armedAt-closedAt;
        latchedAt=armedAt;
        ++runs;
        out.totals.runs=runs;
        out.step=Step::stream;
        return true;
    }

    // k9946 latches a 64-bit byte cursor and the completed-record count.
    bool latch(const uint64_t *closed=nullptr) {
        const auto &d=out.geometry.depth;
        for (;;) {
            uint64_t raw=0,n=0;
            if (closed) n=*closed;
            else if (!c.counts(raw,n)) return fail(Fault::count,uint32_t(r.error));
            const auto now=c.timer.nowUS();
            // At most one record per programmed aperture. This also rejects
            // the retained count of the previous run directly after an ARM.
            const uint64_t limit=(now-armedAt+20)*157/(d.lead()+d.trail())+2;
            if (sealed && n!=done) return fail(Fault::count,uint32_t(n));
            if (n>=done && n<=total && n<=limit) {
                done=uint32_t(n);
                latchedAt=now;
                if (done==total && !completeAt) completeAt=now;
                break;
            }
            if (closed || done || now-armedAt>1000) return fail(Fault::count,uint32_t(n));
            c.timer.pause();
        }
        if (!closed && !c.get(0x201f8,out.status)) return fail(Fault::status);
        if ((out.status&0x100) || (sealed && !record::inputMatches(out.status,b.e.profile.loadMask))) return fail(Fault::status,out.status);
        out.totals.triggers=base+done;
        const uint32_t backlog=done-next;
        out.totals.backlog=backlog;
        if (backlog>out.maximumBacklog) out.maximumBacklog=backlog;
        return true;
    }
    // The transfer count is a PCI read, so the words it covers are already
    // in memory. An unchanged canary is still never taken for a timestamp.
    bool collect() {
        uint64_t bytes=0;
        if (!stamp.transferred(bytes) || bytes%8 || bytes>granted || bytes/8<parsed)
            return fail(Fault::event,uint32_t(bytes));
        __atomic_thread_fence(__ATOMIC_ACQUIRE);
        const uint32_t available=uint32_t(bytes/8);
        while (parsed<available) {
            const auto word=payload::read(stamp.data()+8*parsed);
            if (word==payload::sentinel(8*parsed)) {
                const auto now=c.timer.nowUS();
                if (!stuckAt) stuckAt=now;
                return now-stuckAt<10000 || fail(Fault::event,parsed);
            }
            stuckAt=0;
            if (!out.timeline.add(word)) return fail(Fault::event,parsed);
            ++parsed;
        }
        return true;
    }
    bool observe() {return latch() && collect();}
    // A high-Z reference can sit entirely on one side of the comparator.
    // Send one local pulse per waiting slot. Only the fixed two-record
    // calibration can enter here. Never force an ordinary trigger.
    uint32_t sent=0;
    uint64_t observedAt=0,observedRaw=0;
    bool referencePulse() {
        if (!out.reference || sealed || !out.referenceSelected || sent>=PXIeQuadReferenceRecords ||
            done<sent || r.state!=5 || PXIeLiveRefCancelled(control)) return true;
        const uint64_t now=c.timer.nowUS();
        if (done!=sent || total!=PXIeQuadReferenceRecords || !out.timeline.digital) return fail(Fault::state);
        if (now-out.referenceAt>=PXIeQuadReferenceUS || (observedAt && now-observedAt<1000)) return true;
        uint64_t raw=0,n=0;
        if (!c.counts(raw,n) || n!=done || raw<64 || raw%8) return fail(Fault::count);
        if (!observedAt) {observedAt=now; observedRaw=raw; return true;}
        if (raw<=observedRaw) return fail(Fault::count);
        auto &s=b.serial;
        if (!s.command(6) || !s.is(0x20a30,0) || !s.is(0x20a34,0) || !s.is(trigger::tx,0))
            return fail(Fault::routing);
        if (PXIeLiveRefCancelled(control) || c.timer.nowUS()-out.referenceAt>=PXIeQuadReferenceUS) return true;
        if (!c.put(trigger::rx,0x14000) || !c.put(trigger::rx,0x18000)) return fail(Fault::gate);
        ++sent;
        observedAt=0;
        return true;
    }
    bool seal() {
        if (sealed) return true;
        uint32_t state=0;
        uint64_t raw=0,n=0;
        if (!group.silence(c)) return fail(Fault::fixture);
        if (!c.stopAndCount(state,out.status,raw,n)) return fail(Fault::stop,state);
        if (!completeAt) completeAt=c.timer.nowUS();
        // Latch *after* STOP. One more record can have closed since the
        // preceding read. Never use an incomplete slot or just a REF.
        if (!latch(&n) || !collect()) return false;
        if (!record::inputMatches(out.status,b.e.profile.loadMask)) return fail(Fault::status,out.status);
        if (!group.stopped(done,c.timer.nowUS())) return fail(Fault::gate);
        sealed=fresh=true;
        out.totals.state=state;
        out.totals.seen|=1u<<state;
        __atomic_store_n(&header->progress,pair(state,0),__ATOMIC_RELEASE);
        return true;
    }
    // Latch and release the acquisition state. Zero and one mean that
    // the controller stopped by itself. 14 is a slot transition.
    bool healthy() {
        if (sealed) return stamp.flowing() || fail(Fault::stream);
        if (!c.put(0x20184,0x28) || !c.get(0x201a0,r.state) || !c.put(0x20184,8)) return fail(Fault::state);
        if ((r.state<2 && done!=total) || r.state>16) return fail(Fault::state,r.state);
        if (!group.observe(c,r.state,b.e.profile.loadMask)) return fail(Fault::gate,r.state);
        if (out.geometry.depth.resident) {
            const auto now=c.timer.nowUS();
            if (lastState!=r.state) {stateSince=now; lastState=r.state;}
            __atomic_store_n(&header->progress,pair(r.state,uint32_t(now-stateSince)),__ATOMIC_RELEASE);
        }
        out.totals.state=r.state;
        out.totals.seen|=1u<<r.state;
        return stamp.flowing() || fail(Fault::stream);
    }

    static bool seekReady(uint32_t v) {return v==0x13 || v==0xd3 || v==0x93;}
    // NI k1186 with the writer active. Same two independent samples and
    // 0x53 deferral as the rolling reader.
    bool positioned() {
        const auto begin=c.timer.nowUS();
        for (unsigned i=0,waits=0;i<256 && c.timer.nowUS()-begin<10000;++i) {
            uint32_t v=0;
            if (!c.get(0x21030,v) || (v&3)!=3) return false;
            if (!(v&4) && v!=0x53) {
                if (!seekReady(v) || !c.get(0x21030,v)) return false;
                if (seekReady(v)) return true;
                if (v!=0x53) return false;
            }
            if (v==0x53) {
                ++out.seekWaits;
                if (++waits>8) return false;
            }
            c.timer.pause();
        }
        return false;
    }
    bool endReadout() {
        if (!readout) return true;
        if (!c.put(0x21088,0x20)) return false;
        const auto begin=c.timer.nowUS();
        for (unsigned i=0;i<256 && c.timer.nowUS()-begin<5000;++i) {
            uint32_t v=0;
            if (!c.get(0x21030,v) || (v&3)!=3) return false;
            if (seekReady(v)) {
                readout=false;
                return true;
            }
            c.timer.pause();
        }
        return false;
    }
    // One read of a closed slot. The acquisition and engine 2 continue.
    bool fetch(uint32_t slot,uint32_t seek,uint32_t bytes,PXIeRollingDMA *log=nullptr,unsigned index=0) {
        const auto &g=out.geometry;
        renew();
        if (slot>=g.board.slots || seek%128 || !bytes || bytes%128 || bytes>wave.capacity()-64 ||
            bytes>g.board.span || seek>g.board.span-bytes)
            return fail(Fault::context);
        const uint32_t from=slot*g.board.span;
        payload::fill(wave.data(),bytes+64);
        if (!wave.prime()) return fail(Fault::stream,1);
        if (!c.put(0x2101c,from) || !c.put(0x21020,from+g.board.span) || !c.put(0x21018,from+seek) ||
            !positioned()) return fail(Fault::seek);
        if (!wave.start()) return fail(Fault::link,1);
        if (!wave.open(bytes,true)) return fail(Fault::grant,1);
        PXIeRollingDMA time{};
        time.index=index;
        time.bytes=bytes;
        time.issuedUS=c.timer.nowUS();
        readout=true;
        if (!c.put(0x21088,0x10)) return fail(Fault::transfer);
        for (uint64_t seen=0;;) {
            uint64_t n=0;
            uint32_t left=0;
            const auto at=c.timer.nowUS();
            if (at-time.issuedUS>=30000 || !wave.transferred(n) || n<seen || n>bytes)
                return fail(Fault::transfer,uint32_t(n));
            seen=n;
            if (n==bytes) {
                if (!c.get(dma::Channel<Capture,1>::credit,left)) return fail(Fault::transfer,uint32_t(n));
                if (!left) {
                    if (!wave.flowing() || !wave.transferred(n) || n!=bytes) return fail(Fault::transfer,uint32_t(n));
                    break;
                }
            } else if (n) {
                const auto now=c.timer.nowUS();
                if (!time.firstBytes) {
                    time.firstBytes=uint32_t(n);
                    time.firstUS=time.lastUS=now;
                } else if (n>time.lastBytes && at>time.firstUS) time.lastUS=at;
                time.lastBytes=uint32_t(n);
            }
            if (n<bytes && !wave.healthy()) return fail(Fault::transfer,uint32_t(n));
            c.timer.pause();
        }
        time.doneUS=c.timer.nowUS();
        uint64_t moved=0;
        if (!wave.drain() || wave.drainError) return fail(Fault::drain,1);
        if (!wave.halt(moved) || moved!=bytes) return fail(Fault::halt,uint32_t(moved));
        if (!endReadout()) return fail(Fault::transfer,uint32_t(moved));
        __atomic_thread_fence(__ATOMIC_ACQUIRE);
        // The low six bits of an ADC code are zero. No canary word meets
        // this, so one pass also proves that every word was written.
        uint64_t bits=0;
        for (unsigned i=0;i<bytes;i+=8) bits|=payload::read(wave.data()+i);
        if ((bits&UINT64_C(0x003f003f003f003f)) || !payload::guardIntact(wave.data(),bytes,bytes+64))
            return fail(Fault::payload);
        const auto spent=uint32_t(time.doneUS-time.issuedUS);
        if (spent>out.maximumDMA) out.maximumDMA=spent;
        ++out.transfers;
        if (log) *log=time;
        return true;
    }
    // Copy the part of [at, at+size) that lies in the visible window.
    template<class Move> void visible(uint32_t skip,uint32_t at,const fullRate::Slice &s,Move move) {
        const uint32_t first=skip*8,last=first+out.geometry.visibleBytes(),end=at+s.keep;
        const uint32_t from=at>first ? at:first,to=end<last ? end:last;
        if (from<to) move(from-first,wave.data()+s.skip+(from-at),to-from);
    }

    void overwrite() {
        // On a stopped writer there is no reason to skip a single
        // retained slot. Never carry a partial waveform to a new trigger.
        pages.index=0;
        const uint32_t slots=out.geometry.board.slots;
        // Manual STOP may interrupt a write to the oldest slot. It is
        // unsafe even if only the first line has changed.
        const uint32_t keep=done==total ? slots:sealed ? slots-1:slots/2;
        uint32_t target=done>keep ? done-keep:0;
        if (target<=next) target=next+1;
        out.totals.overwritten+=target-next;
        out.totals.backlog=done-target;
        next=target;
    }
    bool witness(const Plan &p,uint32_t slot,const uint8_t *data) {
        const auto &d=out.geometry.depth;
        // At 4k the second read covers all but the first 128 bytes. The
        // longer frames are read again around the reference, or at the
        // nearer end of the frame.
        const uint32_t offset=d.tiles==1 ? 128:d.witness()*8;
        fullRate::Slice part[2]{};
        uint32_t parts=0;
        if (offset%128 || !Plan::split(out.geometry.board.span,p.begin+offset,witnessBytes,p.written,part,parts))
            return fail(Fault::witness);
        uint32_t at=offset;
        bool same=true;
        for (unsigned i=0;i<parts;++i) {
            if (!fetch(slot,part[i].seek,witnessBytes)) return false;
            visible(p.skip,at,part[i],[&](uint32_t to,const uint8_t *from,uint32_t bytes) {
                same=same && !__builtin_memcmp(data+to,from,bytes);
            });
            at+=part[i].keep;
        }
        if (!observe()) return false;
        // Without the slot there is no proof in either direction.
        if (!out.geometry.board.retains(next,done)) return true;
        ++out.witnesses;
        return same || fail(Fault::witness,1);
    }
    bool page(const Plan &p,uint32_t slot,uint8_t *data,PXIeRecordRingReceipt &x) {
        if (!pages.index) pages.start(out.geometry.board.span,p.witnessAt,latchedAt);
        x.page=pages.index;
        x.pages=pages.count;
        x.seek=pages.position(x.page);
        x.overlap=x.page ? pages.covered-x.seek:0;
        x.written=p.written;
        x.bytes=x.page ? Pages::size:witnessBytes;
        if (!fetch(slot,x.seek,x.bytes,&x.dma[0],x.page)) return false;
        x.dmaUS=uint32_t(x.dma[0].doneUS-x.dma[0].issuedUS);
        x.readUS=c.timer.nowUS();
        x.transfers=x.page+1;
        if (!observe()) return false;
        fresh=true;
        if (!out.geometry.board.retains(next,done)) return true;
        if (!pages.checkPage(wave.data(),x.seek)) return fail(Fault::witness,x.page);
        __builtin_memcpy(data,wave.data(),x.bytes);
        if (x.page==x.pages) {
            x.flags|=PXIeRecordRingWitnessed;
            ++out.witnesses;
            pages.index=0;
        }
        return true;
    }
    bool compact(const Plan &p,uint32_t slot,uint8_t *data,PXIeRecordRingReceipt &x) {
        const auto &g=out.geometry;
        uint32_t at=0;
        for (unsigned i=0;i<p.parts;++i) {
            if (!fetch(slot,p.part[i].seek,g.frameBytes(),&x.dma[i],i)) return false;
            visible(p.skip,at,p.part[i],[&](uint32_t to,const uint8_t *from,uint32_t bytes) {
                __builtin_memcpy(data+to,from,bytes);
            });
            at+=p.part[i].keep;
            x.dmaUS+=uint32_t(x.dma[i].doneUS-x.dma[i].issuedUS);
        }
        x.readUS=c.timer.nowUS();
        x.transfers=p.parts;
        x.bytes=g.visibleBytes();
        if (!observe()) return false;
        fresh=true;
        if (!g.board.retains(next,done)) return true;
        if (sequence==runFirst || !(sequence%PXIeRecordRingWitness)) {
            const auto before=out.transfers;
            if (!witness(p,slot,data)) return false;
            x.transfers+=out.transfers-before;
            x.flags|=PXIeRecordRingWitnessed;
        }
        return true;
    }
    bool deliver() {
        const auto &g=out.geometry;
        const uint32_t record=next,slot=g.board.slot(record),place=packets%g.capacity;
        const auto observed=latchedAt;
        Plan p{};
        const auto issue=p.build(g,out.timeline.row[record],out.timeline.digital,
            record ? out.timeline.at(record-1,Timeline::reference):previous,b.e.bounds,
            record ? g.depth.trail():out.lastTrailTicks);
        if (issue!=Plan::Issue::none) return fail(Fault::plan,uint32_t(issue));
        if (record && g.spacing.code && out.timeline.at(record,Timeline::reference)-
            out.timeline.at(record-1,Timeline::reference)<g.spacing.ticks()) return fail(Fault::spacing);
        auto &receipt=const_cast<PXIeRecordRingReceipt&>(*PXIeRecordRingReceiptAt(ring,place));
        auto *data=const_cast<uint8_t*>(PXIeRecordRingDataAt(ring,g.points,place));
        __atomic_store_n(&receipt.commit,0u,__ATOMIC_RELEASE);
        PXIeRecordRingReceipt x{};
        if (!(g.depth.resident ? page(p,slot,data,x):compact(p,slot,data,x))) return false;
        if (!g.board.retains(record,done)) {
            overwrite();
            return true;
        }
        if (sequence==runFirst) x.flags|=PXIeRecordRingFirst;
        if (p.parts==2) {
            x.flags|=PXIeRecordRingWrapped;
            ++out.wraps;
        }
        for (unsigned k=0;k<Timeline::columns;++k)
            x.event[k]=out.timeline.digital && k==Timeline::phase ? 0:out.timeline.row[record][k];
        x.trigger=base+record;
        x.overwritten=out.totals.overwritten;
        x.armedUS=armedAt;
        x.observedUS=g.depth.resident ? pages.observed:observed;
        x.sequence=sequence;
        x.run=runs-1;
        x.record=record;
        x.slot=slot;
        x.skipGroups=p.skip;
        x.backlog=done-record-1;
        x.publishedUS=c.timer.nowUS();
        if (x.page==x.pages) {
            ++next;
            ++sequence;
            out.totals.backlog=done-next;
            ++out.totals.published;
        }
        __builtin_memcpy(&receipt,&x,sizeof x);
        ++packets;
        __atomic_store_n(&receipt.commit,packets,__ATOMIC_RELEASE);
        PXIeRecordRingPublish(header,packets);
        return true;
    }
    void report() {
        out.totals.polledUS=c.timer.nowUS();
        PXIeRecordRingStatus s=out.totals;
        if (out.step==Step::stream) s.armedUS+=(completeAt ? completeAt:out.totals.polledUS)-armedAt;
        PXIeRecordRingReport(header,&s);
    }
    // Returns true at the end of a run or when the host is finished.
    bool stream() {
        for (unsigned idle=0;;) {
            renew();
            if (!online()) return fail(Fault::offline);
            const auto now=c.timer.nowUS();
            // Bound the wait even for a disconnected or filtered-out
            // internal source. Preserve the terminal STOP count.
            const bool expired=out.reference && now-out.referenceAt>=PXIeQuadReferenceUS;
            if (PXIeLiveRefCancelled(control) || expired) {
                const auto action=PXIeRecordRingStopAction(host);
                if (action==PXIeRecordRingAbort || (!out.filling && action!=PXIeRecordRingKeepClosed)) {
                    out.end=End::cancelled;
                    return true;
                }
                if (!seal()) return false;
                if (next==done) {
                    out.end=out.filling && done==total ? End::full:End::cancelled;
                    return true;
                }
            }
            const auto beat=PXIeRecordRingPulse(host);
            if (beat!=pulse) {pulse=beat; pulseAt=now;}
            if (now-pulseAt>=PXIeRecordRingHeartbeatUS) {out.end=End::abandoned; return true;}
            if (packets>=UINT32_MAX-1) {out.end=End::exhausted; return true;}
            const uint32_t held=packets-PXIeRecordRingConsumed(host);
            if (held>out.geometry.capacity) return fail(Fault::host,held);
            if (!fresh && !observe()) return false;
            if (out.geometry.grouped && !sealed) {
                if (!group.poll(c,done,total)) return fail(Fault::fixture);
                // This count is finite. Freeze both acquisition engines
                // before waiting for delayed DMA or the host's final ACK.
                if (done==total && !seal()) return false;
            }
            fresh=false;
            report();
            if (next==total) {
                if (out.filling) out.end=End::full;
                return true;
            }
            const uint32_t indexed=out.timeline.complete(),ready=done<indexed ? done:indexed;
            if (next<ready) {
                lateAt=0;
                if (held<out.geometry.capacity) {
                    // Wait for space before deciding how far to skip.
                    // A STOP during backpressure can save the entire tail.
                    if (!out.geometry.board.retains(next,done)) {overwrite(); continue;}
                    idle=0;
                    if (!deliver()) return false;
                    continue;
                }
            } else if (next<done) {
                // The record is closed but its timestamps are not here.
                if (!lateAt) lateAt=now;
                if (now-lateAt>=50000) return fail(Fault::late,done-next);
            }
            if (!healthy() || !referencePulse()) return false;
            c.timer.delayUS(idle++<32 ? 100:1000);
        }
    }
    bool endRun() {
        out.step=Step::stop;
        renew();
        uint64_t bytes=0;
        if (!seal()) return false;
        closedAt=completeAt;
        out.totals.armedUS+=closedAt-armedAt;
        // The last words are already in the stream when STOP is confirmed.
        if (!collect()) return false;
        out.totals.triggers=base+=done;
        out.totals.discarded+=done-next;
        out.totals.backlog=0;
        if (const auto seen=out.timeline.seen[Timeline::reference]) {
            previous=out.lastReference=out.timeline.at(seen-1,Timeline::reference);
            // STOP can interrupt a new post-trigger region. Retain its
            // REF for monotonicity, without asserting an unwritten tail.
            out.lastTrailTicks=seen<=done ? out.geometry.depth.trail():0;
        }
        if (!stamp.drain() || stamp.drainError) return fail(Fault::drain,2);
        if (!stamp.halt(bytes) || bytes>granted) return fail(Fault::halt,uint32_t(bytes));
        if (!group.closed(c)) return fail(Fault::gate);
        const bool whole=done==total && next==total;
        if (whole && bytes!=uint64_t(prefix+total*(out.timeline.digital ? 4u:5u))*8)
            return fail(Fault::event,uint32_t(bytes));
        return true;
    }

    // A record count above one cannot be handed to the other Live modes.
    // Arm a single record that waits for a software reference, never send
    // that reference, and stop. The counter then holds zero records.
    bool neutral() {
        uint32_t state=0;
        uint64_t raw=0,n=0;
        if (!c.put(Capture::inputs[Capture::referenceInput],0x18000) || !c.put(0x21098,16) ||
            !c.put(0x202a0,1) || !c.put(0x202a4,0)) return false;
        c.pending=true;
        if (!c.put(0x20184,1) || !c.put(0x20184,8)) return false;
        c.timer.delayUS(500);
        if (!c.stopAndCount(state,out.status,raw,n,true) || n || raw%8 || (raw && raw<64) ||
            raw>=uint64_t(PXIeLiveRefStrideLimit)*PXIeCrossStride ||
            !record::inputMatches(out.status,b.e.profile.loadMask)) return false;
        out.stoppedCount={raw,0,false,true,false};
        return true;
    }
    void close() {
        auto &s=b.serial;
        out.step=Step::close;
        renew();
        if (!online()) {
            fail(Fault::offline);
            out.retained=mastered;
            return;
        }
        uint32_t state=0;
        uint64_t n=0;
        const auto prove=[&](bool passed,Report::Proof bit,Fault f) {
            if (passed) out.flags|=bit;
            else fail(f);
            return passed;
        };
        prove(!c.pending || c.stop(state,false),Report::stopped,Fault::stop);
        bool still=wave.drain();
        still=wave.halt(n) && still;
        still=endReadout() && still;
        still=stamp.drain() && still;
        still=stamp.halt(n) && still;
        if (still && mastered && s.command(6)) {
            // The next Live arm expects an empty timestamp counter. A
            // start clears it, and no credit is given before the stop.
            still=stamp.prime() && stamp.start();
            still=stamp.drain() && still;
            still=stamp.halt(n) && !n && still;
        }
        prove(still,Report::quiet,Fault::quiet);
        renew();
        const bool off=prove(s.set(2),Report::masterOff,Fault::master);
        const bool ioSafe=off && group.release(c);
        if (!ioSafe) fail(Fault::routing);
        if (gated && off && mode(link::modeLA)) gated=false;
        const bool clean=still && off;
        prove(clean && wave.erase() && stamp.erase(),Report::erased,Fault::erase);
        const bool halted=prove(clean && wave.reset() && stamp.reset() && allStopped(),Report::idle,Fault::halt);
        if (prove(halted && !gated && (!windowed || mode(link::originalMode)),Report::reverted,Fault::revert)) windowed=false;
        renew();
        prove(!configured || (ioSafe && (out.flags&Report::stopped) && halted && !windowed && neutral()),Report::neutral,Fault::neutral);
        const bool narrow=off && wave.release();
        prove(off && stamp.release() && narrow && ioSafe,Report::routes,Fault::release);
        renew();
        uint32_t released=0;
        const bool restored=!entered || (off && b.restore(false) && (!b.e.profile.loadMask ||
            (c.get(0x201f8,released) && record::inputMatches(released,0))));
        out.referenceReleased=out.reference && restored && s.returned && !s.uncertain && !s.touched;
        prove(restored && (!out.referenceSelected || out.referenceReleased),Report::frontend,Fault::restore);
        prove(s.set(0),Report::decodeOff,Fault::command);
        out.retained=!(clean && halted && !windowed && (out.flags&Report::erased) && (out.flags&Report::decodeOff));
    }
    void unmap() {
        if (out.retained) return;
        const bool a=wave.unmap(waves,out.geometry.frameBytes());
        const bool z=stamp.unmap(events,granted);
        if (a && z) out.flags|=Report::unmapped;
        else {
            fail(Fault::unmap,wave.maps.code ? wave.maps.code:stamp.maps.code);
            out.retained=((wave.maps.flags|stamp.maps.flags)&link::retained)!=0;
        }
    }
public:
    // refStop is the Live control page. The record counters follow it.
    Session(PCI *pci,uint8_t bar,Timer &timer,uint32_t *up,Report &result,Waves &first,Events &second,
            uint8_t *memory,const PXIeLiveRefControl *refStop):
        out(result),b(pci,bar,timer,result.front.edge,up),c(b.c),r(b.r),wave(c),stamp(c),
        waves(first),events(second),ring(memory),control(refStop),
        host(PXIeRecordRingControlAt(const_cast<PXIeLiveRefControl*>(refStop))),
        header(reinterpret_cast<PXIeRecordRingHeader*>(memory)) {}

    void run(const calibration::Result *cal,const Sweep *sweep,const liveRef::Choice &choice,
             const liveRef::Journal &book,uint64_t rollingStop,uint64_t registry,uint32_t run=maxRun,bool allowProbe=false,bool reference=false) {
        if (out.attempted) return;
        out.attempted=out.finished=true;
        auto &e=b.e;
        const auto began=c.timer.nowUS();
        const uint32_t policy=control ? __atomic_load_n(&host->policy,__ATOMIC_ACQUIRE):0;
        const uint32_t limit=control ? __atomic_load_n(&host->limit,__ATOMIC_RELAXED):0;
        out.reference=reference;
        out.filling=policy==PXIeRecordRingFill;
        const uint32_t records=PXIeRecordRingTotal(Geometry::length(choice),policy,limit);
        // Tests shorten a circular run. The FPGA count of Fill is the limit.
        const uint32_t expectedMode=choice.oneRecord ? pxieLiveOneMode(choice.io):uint32_t(PXIeADCMode);
        if (!ring || !control || !c.online || !cal || !cal->ok() || !records ||
            (reference && !referenceAllowed(choice,policy,limit)) ||
            dma::converterMode(c.timer,0)!=expectedMode ||
            (choice.oneRecord && (!pxieTomicOneCalibrated(cal->image,sizeof cal->image,expectedMode) ||
                (!sweep && !choice.multiRecord && !choice.liveLoad && choice.presetKey()!=PXIeRollingFront))) ||
            !RecordGroup::accepts(choice,control,host,records,allowProbe) ||
            !out.geometry.make(choice,out.filling || run==maxRun ? records:run) ||
            !r.begin() || PXIeRecordRingConsumed(host)) {
            fail(Fault::context);
            return;
        }
        if (book.pending) r.handoff=book.stopped;
        else if (rollingStop) r.handoff={rollingStop,0,false};
        if (r.handoff.active()) {
            if (r.handoff.fromBuffer || !r.handoff.matches(r.handoff.raw,r.handoff.records)) {fail(Fault::context); return;}
            r.rearmed=true;
            e.previousReceiver=analogIdleRX;
        }
        e.io.code=choice.frontCode();
        e.io.baseClock=choice.baseClock();
        if (!out.front.configure(cal,sweep,choice.key,true,!sweep,choice.liveLoad,true) ||
            !pxieTomicTDC(cal->image,sizeof cal->image,&e.bounds) || e.bounds.minCode<60 || e.bounds.maxCode>200) {
            fail(Fault::context);
            return;
        }
        previous=out.lastReference=book.lastReference;
        out.lastTrailTicks=book.lastTrailTicks;
        out.timeline.digital=reference || e.io.coarse();
        __builtin_memset(ring,0,PXIeRecordRingDataOffset);
        auto &h=*header;
        const auto &g=out.geometry;
        const auto &p=e.profile;
        h.registry=registry;
        h.converterKey=choice.oneRecord ? choice.io:0;
        h.referenceTag=reference ? uint32_t(PXIeQuadReferenceTag):choice.liveLoad;
        h.ticket=choice.token();
        h.points=g.points;
        h.capacity=g.capacity;
        h.boardSlots=g.board.slots;
        h.boardSpan=g.board.span;
        h.divider=g.depth.divider;
        h.leadTicks=uint32_t(g.depth.lead());
        h.trailTicks=uint32_t(g.depth.trail());
        h.leadHigh=uint32_t(g.depth.lead()>>32);
        h.trailHigh=uint32_t(g.depth.trail()>>32);
        h.depthProtocol=g.depth.resident ? PXIeRecordRingDepthProtocol:0;
        h.eventWords=out.timeline.digital ? 4:5;
        h.policy=policy;
        h.total=g.board.total;
        h.lowDAC=p.low[e.channel];
        h.highDAC=p.high[e.channel];
        for (unsigned i=0;i<2;++i) h.offsetDAC[i]=p.bias[i][center];
        h.minCode=e.bounds.minCode;
        h.maxCode=e.bounds.maxCode;
        h.beganUS=began;
        h.priorReference=book.lastReference;
        h.priorTrailTicks=book.lastTrailTicks;
        group.init(choice,h,control,host,g.spacing.ticks(),allowProbe);
        h.version=PXIeRecordRingProtocol;
        h.signature=PXIeRecordRingSignature;
        PXIeRecordRingSetPhase(header,PXIeRecordRingArming);
        out.step=Step::buffers;
        c.start=began;
        bool good=c.available() && b.serial.command(0);
        if (!good) fail(Fault::command);
        else if (PXIeLiveRefCancelled(control)) {
            // STOP can arrive between method admission and this call.
            // Nothing has been mapped or enabled. Preserve the previous
            // journal verbatim, including a nonzero partial-pair cursor.
            out.flags=Report::proof;
            out.end=End::cancelled;
        } else if (!wave.map(waves,g.extent()) || !stamp.map(events,PXIeBulkBufferBytes)) {
            // Nothing on the card was touched, and decode is still off.
            good=fail(Fault::buffers,wave.maps.code ? wave.maps.code:stamp.maps.code);
            wave.pages.release(waves,wave.maps);
            stamp.pages.release(events,stamp.maps);
            out.retained=((wave.maps.flags|stamp.maps.flags)&link::retained)!=0;
            if (!out.retained) out.flags=Report::proof;
        } else if (PXIeLiveRefCancelled(control)) {
            // Both maps exist but PCI memory decode is still disabled.
            // Require the normal release and integrity checks.
            out.flags=Report::proof&~Report::unmapped;
            out.end=End::cancelled;
            unmap();
        } else {
            if (!b.serial.set(2)) fail(Fault::command);
            else if (open()) {
                pulse=PXIeRecordRingPulse(host);
                pulseAt=c.timer.nowUS();
                for (;;) {
                    // Check before the first ARM as well as every rearm.
                    // After front setup the counter was programmed, so
                    // close() must still leave a neutral STOP handoff.
                    if (PXIeLiveRefCancelled(control)) {
                        out.end=End::cancelled;
                        break;
                    }
                    if (!beginRun()) break;
                    PXIeRecordRingSetPhase(header,PXIeRecordRingRunning);
                    if (!stream() || !endRun() || out.end!=End::none) break;
                }
            }
            close();
            unmap();
        }
        renew();
        if (out.fault!=Fault::none) out.end=End::failed;
        out.step=Step::final;
        out.elapsedUS=c.timer.nowUS()-began;
        h.fault=uint32_t(out.fault);
        h.faultAt=out.faultAt;
        h.faultValue=out.faultValue;
        report();
        PXIeRecordRingSetPhase(header,out.ok() ? PXIeRecordRingClosed:PXIeRecordRingFailed);
    }
};

// The request ends with an idle single-record counter, so the other Live
// modes and the rolling recorder continue from it as after any Live arm.
// If the counter was never changed, the journal stays as it is.
inline bool commit(liveRef::Journal &book,const liveRef::Choice &choice,Report &x) {
    if (x.committed || !x.restored() || book.ordinal+1!=choice.ordinal || !x.stoppedCount.fromRef || x.stoppedCount.records) return false;
    book.ordinal=choice.ordinal;
    book.pending=true;
    book.pairStamp=book.pinPairStamp=false;
    book.stopped=x.stoppedCount;
    book.forgetBus();
    if (x.lastReference) {
        book.lastReference=x.lastReference;
        book.lastTrailTicks=x.lastTrailTicks;
    }
    return x.committed=true;
}
// Counters and fault codes only. No bus address is ever part of a reply.
inline void encode(const Report &x,uint64_t registry,uint64_t ticket,uint64_t (&v)[PXIeRecordRingWords]) {
    const auto &t=x.totals;
    v[0]=pair(PXIeRecordRingSignature,PXIeRecordRingProtocol);
    v[1]=registry;
    v[2]=ticket;
    v[3]=pair(uint32_t(x.fault),uint32_t(x.failedStep));
    v[4]=pair(x.faultAt,x.faultValue);
    v[5]=pair(uint32_t(x.end),t.runs);
    v[6]=t.triggers;
    v[7]=t.published;
    v[8]=t.overwritten;
    v[9]=t.discarded;
    v[10]=t.armedUS;
    v[11]=t.gapUS;
    v[12]=x.lastReference;
    v[13]=pair(x.flags,uint32_t(x.restored())|(x.committed ? 2u:0u));
    v[14]=pair(x.transfers,x.witnesses);
    v[15]=pair(x.maximumDMA,x.maximumBacklog);
}
} // namespace topaz::analog::multi
