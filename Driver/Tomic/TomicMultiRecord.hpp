#pragma once
#include "TomicLiveRef.hpp"
#include "../DMA/DMAChannel.hpp"
#include "../../Shared/Headers/RecordRing.h"

// Hardware multi-record acquisition with concurrent DMA streaming.
//
// One ARM requests PXIeRecordRingRun records. The FPGA closes a record,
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

struct Geometry {
    LiveDepth depth{};
    SlotRing board{};
    uint32_t points=0,capacity=0;
    constexpr uint32_t frameBytes() const {return depth.transfer()*8;}
    constexpr uint32_t visibleBytes() const {return depth.groups()*8;}
    constexpr uint32_t extent() const {return depth.tiles==1 ? PXIeWaveBufferBytes:PXIeBulkBufferBytes;}
    bool make(const liveRef::Choice &c,uint32_t total=maxRun) {
        if (!c.passiveInput() || c.dual || c.resident || c.holdoff || !c.quarter) return false;
        depth=c.depth();
        if (!depth.valid() || !depth.enabled()) return false;
        points=depth.groups()*2;
        capacity=PXIeRecordRingCapacity(points);
        const uint32_t span=PXIeRecordRingSpan(points);
        if (!capacity || !span || total>maxRun) return false;
        board={span,PXIeRecordRingSlots(points),total};
        // Room for the frame and one whole transfer on both sides of it,
        // even if a wrap inside the slot needs two overlapping reads.
        return board.valid() && 3u*frameBytes()+2048u<=span && visibleBytes()==points*4 &&
            capacity<=PXIeRecordRingReceipts && uint64_t(capacity)*points*4<=PXIeRecordRingDataBytes;
    }
};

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
    uint32_t skip=0,parts=0;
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
    Issue build(const Geometry &g,const uint64_t (&row)[Timeline::columns],bool digital,uint64_t previous,PXIeTomicTDC t) {
        using T=Timeline;
        const auto &d=g.depth;
        const uint64_t a=row[T::start]&valueMask,ref=row[T::reference]&valueMask,fine=row[T::phase]&valueMask;
        if (!a || ref<=a || ref!=(row[T::sync]&valueMask) ||
            (previous && (a<=previous || a-previous<d.trail()))) return Issue::reference;
        const uint64_t dt=ref-a;
        if (dt<d.lead()) return Issue::lead;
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
        // A trigger at the first permitted tick, moved back by its fine
        // phase, can fall one group before the programmed lead. The frame
        // still has a whole transfer in front of it.
        if (center+1<d.before()) return Issue::center;
        const uint64_t first=center-d.visibleBefore(),aligned=first/16*16;
        skip=uint32_t(first-aligned);
        begin=aligned*8;
        written=(expected+late)*64;
        return split(g.board.span,begin,g.frameBytes(),written,part,parts) ? Issue::none:Issue::window;
    }
};

enum class Fault : uint32_t {
    none,context,buffers,command,identity,isolate,select,front,window,master,stream,link,grant,
    layout,arm,state,status,count,event,late,plan,seek,transfer,payload,witness,host,offline,
    stop,drain,halt,quiet,erase,revert,neutral,release,restore,unmap
};
enum class Step : uint32_t {start,buffers,open,arm,stream,stop,close,final};
enum class End : uint32_t {none,cancelled,abandoned,exhausted,failed,full};

struct Report {
    enum Proof : uint32_t {
        stopped=1,quiet=2,masterOff=4,erased=8,idle=16,reverted=32,neutral=64,
        routes=128,frontend=256,decodeOff=512,unmapped=1024
    };
    static constexpr uint32_t proof=(unmapped<<1)-1;
    bool attempted=false,finished=false,retained=false,committed=false,filling=false;
    sense::Report front{};
    Geometry geometry{};
    Fault fault=Fault::none;
    Step step=Step::start,failedStep=Step::start;
    End end=End::none;
    uint32_t faultAt=0,faultValue=0,detail=0,flags=0;
    PXIeRecordRingStatus totals{};
    uint64_t lastReference=0;
    record::Handoff stoppedCount{};
    uint64_t reads=0,writes=0,elapsedUS=0;
    uint32_t transfers=0,witnesses=0,wraps=0,maximumDMA=0,maximumBacklog=0,seekWaits=0,status=0;
    Timeline timeline{};
    bool restored() const {return attempted && finished && !retained && flags==proof;}
    bool ok() const {return restored() && fault==Fault::none && end!=End::none && end!=End::failed;}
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
    // Fill only. Set by STOP: deliver up to here before the card is stopped.
    uint32_t wanted=0;
    bool stopping=false;
    uint64_t armedAt=0,latchedAt=0,stuckAt=0,lateAt=0,base=0,previous=0;
    // First sight of the last requested record. The FPGA takes no trigger
    // after it, so this time does not count as armed.
    uint64_t completeAt=0;
    uint32_t sequence=0,runs=0,pulse=0;
    uint64_t pulseAt=0,closedAt=0;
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
        const bool ready=sense::prepare(b,{},{},false,2,nullptr,out.geometry.depth);
        configured=(r.flags&record::memory)!=0;
        if (!ready) return fail(Fault::front,uint32_t(r.error));
        if (!b.e.active.route && !b.e.fixedSelection()) return fail(Fault::front,uint32_t(record::Error::mode));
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
        stuckAt=lateAt=completeAt=0;
        fresh=false;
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
        if (runs) out.totals.gapUS+=armedAt-closedAt;
        latchedAt=armedAt;
        ++runs;
        out.totals.runs=runs;
        out.step=Step::stream;
        return true;
    }

    // k9946 latches a 64-bit byte cursor and the completed-record count.
    bool latch() {
        const auto &d=out.geometry.depth;
        for (;;) {
            uint64_t raw=0,n=0;
            if (!c.counts(raw,n)) return fail(Fault::count,uint32_t(r.error));
            const auto now=c.timer.nowUS();
            // At most one record per programmed aperture. This also rejects
            // the retained count of the previous run directly after an ARM.
            const uint64_t limit=(now-armedAt+20)*157/(d.lead()+d.trail())+2;
            if (n>=done && n<=total && n<=limit) {
                done=uint32_t(n);
                latchedAt=now;
                if (done==total && !completeAt) completeAt=now;
                break;
            }
            if (done || now-armedAt>1000) return fail(Fault::count,uint32_t(n));
            c.timer.pause();
        }
        if (!c.get(0x201f8,out.status)) return fail(Fault::status);
        if (out.status&0x100) return fail(Fault::status,out.status);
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
    // Latch and release the acquisition state. Zero and one mean that
    // the controller stopped by itself. 14 is a slot transition.
    bool healthy() {
        if (!c.put(0x20184,0x28) || !c.get(0x201a0,r.state) || !c.put(0x20184,8)) return fail(Fault::state);
        if (r.state<2 || r.state>16) return fail(Fault::state,r.state);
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
        if (slot>=g.board.slots || seek%128 || bytes%128 || bytes>wave.capacity()-64 || seek>g.board.span-bytes)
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
        const uint32_t half=out.geometry.board.slots/2;
        uint32_t target=done>half ? done-half:0;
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
    bool deliver() {
        const auto &g=out.geometry;
        const uint32_t record=next,slot=g.board.slot(record),place=sequence%g.capacity;
        const auto observed=latchedAt;
        Plan p{};
        const auto issue=p.build(g,out.timeline.row[record],out.timeline.digital,
            record ? out.timeline.at(record-1,Timeline::reference):previous,b.e.bounds);
        if (issue!=Plan::Issue::none) return fail(Fault::plan,uint32_t(issue));
        auto &receipt=const_cast<PXIeRecordRingReceipt&>(*PXIeRecordRingReceiptAt(ring,place));
        auto *data=const_cast<uint8_t*>(PXIeRecordRingDataAt(ring,g.points,place));
        __atomic_store_n(&receipt.commit,0u,__ATOMIC_RELEASE);
        PXIeRecordRingReceipt x{};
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
        if (!observe()) return false;
        fresh=true;
        if (!g.board.retains(record,done)) {
            overwrite();
            return true;
        }
        const bool first=sequence==runFirst;
        if (first || !(sequence%PXIeRecordRingWitness)) {
            const auto before=out.transfers;
            if (!witness(p,slot,data)) return false;
            if (!g.board.retains(record,done)) {
                overwrite();
                return true;
            }
            x.transfers+=out.transfers-before;
            x.flags|=PXIeRecordRingWitnessed;
        }
        if (first) x.flags|=PXIeRecordRingFirst;
        if (p.parts==2) {
            x.flags|=PXIeRecordRingWrapped;
            ++out.wraps;
        }
        for (unsigned k=0;k<Timeline::columns;++k)
            x.event[k]=out.timeline.digital && k==Timeline::phase ? 0:out.timeline.row[record][k];
        x.trigger=base+record;
        x.overwritten=out.totals.overwritten;
        x.armedUS=armedAt;
        x.observedUS=observed;
        x.sequence=sequence;
        x.run=runs-1;
        x.record=record;
        x.slot=slot;
        x.skipGroups=p.skip;
        x.backlog=done-record-1;
        x.bytes=g.visibleBytes();
        x.publishedUS=c.timer.nowUS();
        ++next;
        out.totals.backlog=done-next;
        ++out.totals.published;
        __builtin_memcpy(&receipt,&x,sizeof x);
        ++sequence;
        __atomic_store_n(&receipt.commit,sequence,__ATOMIC_RELEASE);
        PXIeRecordRingPublish(header,sequence);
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
            if (PXIeLiveRefCancelled(control)) {
                if (!out.filling) {out.end=End::cancelled; return true;}
                // Every record that was complete when STOP arrived is still
                // on the card. Deliver those first, with the engine running.
                if (!stopping) {
                    if (!fresh && !observe()) return false;
                    fresh=true;
                    stopping=true;
                    wanted=done;
                }
                if (next>=wanted) {out.end=next==total ? End::full:End::cancelled; return true;}
            }
            const auto beat=PXIeRecordRingPulse(host);
            if (beat!=pulse) {pulse=beat; pulseAt=now;}
            if (now-pulseAt>=PXIeRecordRingHeartbeatUS) {out.end=End::abandoned; return true;}
            if (sequence>=UINT32_MAX-1) {out.end=End::exhausted; return true;}
            const uint32_t held=sequence-PXIeRecordRingConsumed(host);
            if (held>out.geometry.capacity) return fail(Fault::host,held);
            if (!fresh && !observe()) return false;
            fresh=false;
            report();
            if (next==total) {
                if (out.filling) out.end=End::full;
                return true;
            }
            const uint32_t indexed=out.timeline.complete(),ready=done<indexed ? done:indexed;
            if (next<ready) {
                lateAt=0;
                if (!out.geometry.board.retains(next,done)) {overwrite(); continue;}
                if (held<out.geometry.capacity) {
                    idle=0;
                    if (!deliver()) return false;
                    continue;
                }
            } else if (next<done) {
                // The record is closed but its timestamps are not here.
                if (!lateAt) lateAt=now;
                if (now-lateAt>=50000) return fail(Fault::late,done-next);
            }
            if (!healthy()) return false;
            c.timer.delayUS(idle++<32 ? 100:1000);
        }
    }
    bool endRun() {
        out.step=Step::stop;
        renew();
        uint32_t state=0;
        uint64_t raw=0,n=0,bytes=0;
        if (!c.stop(state,false)) return fail(Fault::stop,state);
        closedAt=completeAt ? completeAt:c.timer.nowUS();
        out.totals.armedUS+=closedAt-armedAt;
        if (!c.counts(raw,n) || n<done || n>total) return fail(Fault::count,uint32_t(n));
        if (!c.get(0x201f8,out.status) || !record::inputMatches(out.status,0)) return fail(Fault::status,out.status);
        done=uint32_t(n);
        // The last words are already in the stream when STOP is confirmed.
        if (!collect()) return false;
        out.totals.triggers=base+=done;
        out.totals.discarded+=done-next;
        out.totals.backlog=0;
        if (const auto seen=out.timeline.seen[Timeline::reference])
            previous=out.lastReference=out.timeline.at(seen-1,Timeline::reference);
        if (!stamp.drain() || stamp.drainError) return fail(Fault::drain,2);
        if (!stamp.halt(bytes) || bytes>granted) return fail(Fault::halt,uint32_t(bytes));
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
        if (!c.stop(state,false) || !c.counts(raw,n) || n || raw%8 || (raw && raw<64) ||
            raw>=uint64_t(PXIeLiveRefStrideLimit)*PXIeCrossStride || !c.get(0x201f8,out.status) ||
            !record::inputMatches(out.status,0)) return false;
        r.flags|=record::stopped;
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
        if (gated && off && mode(link::modeLA)) gated=false;
        const bool clean=still && off;
        prove(clean && wave.erase() && stamp.erase(),Report::erased,Fault::erase);
        const bool halted=prove(clean && wave.reset() && stamp.reset() && allStopped(),Report::idle,Fault::halt);
        if (prove(halted && !gated && (!windowed || mode(link::originalMode)),Report::reverted,Fault::revert)) windowed=false;
        renew();
        prove(!configured || ((out.flags&Report::stopped) && halted && !windowed && neutral()),Report::neutral,Fault::neutral);
        const bool narrow=off && wave.release();
        prove(off && stamp.release() && narrow,Report::routes,Fault::release);
        renew();
        prove(!entered || (off && b.restore(false)),Report::frontend,Fault::restore);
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
             const liveRef::Journal &book,uint64_t rollingStop,uint64_t registry,uint32_t run=maxRun) {
        if (out.attempted) return;
        out.attempted=out.finished=true;
        auto &e=b.e;
        const auto began=c.timer.nowUS();
        const uint32_t policy=control ? __atomic_load_n(&host->policy,__ATOMIC_ACQUIRE):0;
        const uint32_t limit=control ? __atomic_load_n(&host->limit,__ATOMIC_RELAXED):0;
        out.filling=policy==PXIeRecordRingFill;
        const uint32_t records=PXIeRecordRingTotal(choice.depth().groups()*2,policy,limit);
        // Tests shorten a circular run. The FPGA count of Fill is the limit.
        if (!ring || !control || !c.online || !cal || !cal->ok() || !records ||
            !out.geometry.make(choice,out.filling ? records:run) ||
            !r.begin() || PXIeRecordRingConsumed(host) || PXIeLiveRefCancelled(control)) {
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
        if (!out.front.configure(cal,sweep,choice.key,true,!sweep) ||
            !pxieTomicTDC(cal->image,sizeof cal->image,&e.bounds) || e.bounds.minCode<60 || e.bounds.maxCode>200) {
            fail(Fault::context);
            return;
        }
        previous=out.lastReference=book.lastReference;
        out.stoppedCount=r.handoff;
        out.timeline.digital=e.io.coarse();
        __builtin_memset(ring,0,PXIeRecordRingDataOffset);
        auto &h=*header;
        const auto &g=out.geometry;
        const auto &p=e.profile;
        h.registry=registry;
        h.ticket=choice.token();
        h.points=g.points;
        h.capacity=g.capacity;
        h.boardSlots=g.board.slots;
        h.boardSpan=g.board.span;
        h.divider=g.depth.divider;
        // Compact records only. The longest needs 7185 ticks per divider step.
        h.leadTicks=uint32_t(g.depth.lead());
        h.trailTicks=uint32_t(g.depth.trail());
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
        h.version=PXIeRecordRingProtocol;
        h.signature=PXIeRecordRingSignature;
        PXIeRecordRingSetPhase(header,PXIeRecordRingArming);
        out.step=Step::buffers;
        c.start=began;
        bool good=c.available() && b.serial.command(0);
        if (!good) fail(Fault::command);
        else if (!wave.map(waves,g.extent()) || !stamp.map(events,PXIeBulkBufferBytes)) {
            // Nothing on the card was touched, and decode is still off.
            good=fail(Fault::buffers,wave.maps.code ? wave.maps.code:stamp.maps.code);
            wave.pages.release(waves,wave.maps);
            stamp.pages.release(events,stamp.maps);
            out.retained=((wave.maps.flags|stamp.maps.flags)&link::retained)!=0;
            if (!out.retained) out.flags=Report::proof;
        } else {
            if (!b.serial.set(2)) fail(Fault::command);
            else if (open()) {
                pulse=PXIeRecordRingPulse(host);
                pulseAt=c.timer.nowUS();
                bool more=true;
                while (more && beginRun()) {
                    PXIeRecordRingSetPhase(header,PXIeRecordRingRunning);
                    more=stream() && endRun() && out.end==End::none;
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
    book.acceptedBus=book.busListener=0;
    book.diagnosticBus=false;
    book.busReadyUS=0;
    if (x.lastReference) book.lastReference=x.lastReference;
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
