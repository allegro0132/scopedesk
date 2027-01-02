#pragma once
#include "StreamBlocks.hpp"
#include "../../Shared/Headers/RollingRing.h"

namespace topaz::stream {
static_assert(PXIeRollingInfoOffset+sizeof(PXIeRollingInfo)<PXIeRingPage);
static_assert(PXIeRollingInfoOffset+sizeof(PXIeRollingInfo)<=PXIeRollingDMAOffset);
static_assert(PXIeRollingDMAOffset+sizeof(PXIeRollingTransfers)<=PXIeRingPage);
static_assert(PXIeRingStartOffset+2*PXIeRingStartWords*sizeof(uint64_t)<=PXIeRollingInfoOffset);
static_assert(PXIeRingGatesOffset+6*sizeof(PXIeBarrier)<PXIeRingPage);
static_assert(PXIeRingStride%PXIeBulkBlockBytes>PXIeStreamOverlap &&
              PXIeRingStride%PXIeEightBlockBytes>PXIeStreamOverlap);
static_assert(PXIeRollingMaxFrames+PXIeStreamStartupPolls<UINT32_MAX);
static_assert(!PXIeStreamBias && PXIeStreamNormalADC);
static_assert(uint32_t(Step::summary)==PXIeRollingComplete);

// Never retain mapping addresses or a transfer across controller calls.
// Only the immediately preceding closed payload survives for comparison.
struct RollingState {
    using Small=dma::WaveTransfer<true,false,true,false,2,false,true,PXIeSweep512K>;
    using Large=dma::WaveTransfer<true,false,true,false,2,false,true,PXIeSweep8M>;
    record::Result result;
    Producer &q;
    const uint64_t registry, previous;
    const uint32_t method, round, role;
    unsigned loadMask=0;
    launch::Receipt launch{};
    bool paired() const {return role!=0;}
    bool source() const {return role==PXIeLaunchSource;}
    uint64_t raw=0, stop=0, first=0, started=0, latest=0, readCount=0, writeCount=0;
    PXIeRollingPath last{};
    uint32_t startup=0, startupRelatch=0;
    uint32_t seekWaits=0, confirmWaits=0, lastConfirmFrame=0;
    // A peak of four says nothing about which slot was outstanding when
    // the next transfer timed out. Snapshot the CPU page on that path only.
    // Neither field grants credit or changes the terminal receipt.
    uint64_t paceGapUS=0;
    uint32_t pacePending=0;
    void notePaceTimeout(uint64_t at) {
        if (step!=Step::pace || result.error!=record::Error::timeout || at<=latest || !q.control) return;
        const auto ack=PXIeRingCopied(q.control);
        if (ack<q.acknowledged || ack>q.next || q.next-ack>PXIeBulkSlots) return;
        paceGapUS=at-latest;
        pacePending=q.next-ack;
    }
    uint32_t lastDiscarded=0, lastFirst=0, lastSecond=0;
    Step step=Step::entry;
    BlockIssue issue=BlockIssue::none;
    bool accepted=false;

    RollingState(Producer &queue,uint64_t id,uint32_t selector,const Journal &book,uint32_t tag=0):
        q(queue),registry(id),previous(book.rollingStop),method(selector),round(book.closed+1),role(tag) {}

    bool freshStart() const {
        if (q.granted || q.launched || q.launchClosed || PXIeDuoOffer(q.header) || q.header->duo) return false;
        if (!paired()) return !PXIeRollingPaired(method);
        if (!PXIeRollingPaired(method) || !PXIeDuoStartTag(role)) return false;
        const auto gates=PXIeDuoStartGates(q.control);
        for (unsigned i=0;i<=PXIeLaunchSteps;++i)
            if (PXIeWaiting(gates+i) || PXIeReleased(gates+i)) return false;
        for (unsigned j=0;j<2;++j) {
            const auto p=PXIeDuoStartWords(q.header,j);
            for (unsigned i=0;i<PXIeRingStartWords;++i) if (p[i]) return false;
        }
        return true;
    }
    bool saveStart(bool closed) {
        if (!paired() || q.launched!=closed || q.launchClosed || !q.duo ||
            launch.liveRearm!=(previous!=0) || q.header->duo!=method || !launch.setupWord() || launch.source!=source() ||
            !launch.ok(!closed,closed?q.next:0) || (closed ? !q.next:q.next!=0) ||
            !record::inputMatches(launch.waitStatus,0) || !record::inputMatches(launch.runStatus,0))
            return false;
        auto gates=PXIeDuoStartGates(q.control);
        for (unsigned i=0;i<=PXIeLaunchSteps;++i) {
            const auto t=i<launch.count() ? launch.gates[i].offer:0;
            if (PXIeWaiting(gates+i)!=t || PXIeReleased(gates+i)!=t) return false;
        }
        auto words=reinterpret_cast<uint64_t*>(reinterpret_cast<uint8_t*>(q.header)+PXIeRingStartOffset);
        launch.encode(registry,words+unsigned(closed)*PXIeRingStartWords);
        if (closed) q.launchClosed=true;
        else q.launched=true;
        return true;
    }

    bool begin(Journal &book,uint64_t request) {
        if (!registry || !PXIeRollingDivisor(method) || !q.control || !q.header ||
            q.largeMapping!=PXIeRollingMapping(method) || book.attempted!=book.closed ||
            book.closed+1!=round || !request || !freshStart() ||
            request!=(paired()?PXIeRollingPairRequest(round):PXIeRollingRequest(round)) ||
            previous!=book.rollingStop ||
            (round>1 ? !book.rollingReady() : (!book.ready() || previous || book.source)) ||
            q.next || q.acknowledged || q.highWater || q.stopping || q.duo ||
            PXIeRingCopied(q.control) || PXIeRingStopping(q.control) ||
            PXIeDuoReleased(q.control) || PXIeDuoCancelled(q.control) ||
            PXIeRingCount(q.header) || PXIeRingState(q.header) || q.header->api || q.header->registry)
            return false;
        ++book.attempted;
        auto h=q.header;
        h->api=PXIeStampAPI;
        h->registry=registry;
        q.duo=paired();
        h->duo=q.duo ? method:0;
        h->limit=PXIeRollingMaxFrames;
        h->divisor=PXIeRollingDivisor(method);
        if (q.duo) {
            auto v=reinterpret_cast<PXIeRollingTransfers*>(reinterpret_cast<uint8_t*>(h)+PXIeRollingDMAOffset);
            v->format=PXIeRollingFormat(method);
        }
        __atomic_store_n(&h->state,PXIeRingRunning,__ATOMIC_RELEASE);
        return true;
    }
    // No device address or time comes from the writable page. A stale
    // or invented ACK cannot turn into a new transfer or an extra turn.
    bool observe() {
        const auto ack=PXIeRingCopied(q.control), stopping=PXIeRingStopping(q.control);
        if (ack>q.next || ack<q.acknowledged || q.next-ack>PXIeBulkSlots ||
            stopping>1 || (q.stopping && !stopping) ||
            q.duo!=paired() || PXIeDuoCancelled(q.control) ||
            PXIeRingState(q.header)!=PXIeRingRunning || q.next!=PXIeRingCount(q.header))
            return result.fail(record::Error::context);
        const auto turn=PXIeDuoReleased(q.control), offer=PXIeDuoOffer(q.header);
        if (paired()) {
            if (q.header->duo!=method || offer<q.granted || offer>q.next+1 ||
                turn<q.granted || turn>offer || q.granted<q.next || q.next-ack>1 ||
                (stopping && (turn!=q.next || offer!=q.next+1 || ack!=q.next ||
                              !PXIeRollingBoundary(method,q.next))))
                return result.fail(record::Error::context);
        } else if (turn || offer || q.header->duo) return result.fail(record::Error::context);
        q.acknowledged=ack;
        q.stopping=stopping!=0;
        return true;
    }
    bool stopHere() const {return q.stopping && PXIeRollingBoundary(method,q.next);}
    bool credit() const {return q.next-q.acknowledged<PXIeBulkSlots;}
    template<class Wave>
    bool publish(const Wave &wave,const PXIeRollingPath &p,uint64_t before,uint64_t after,
                 uint64_t begin,uint64_t end,uint32_t centers) {
        if (!observe() || !credit() || q.next>=PXIeRollingMaxFrames ||
            (paired() && (!q.launched || q.launchClosed || q.granted!=q.next+1 ||
                          q.acknowledged!=q.next || q.stopping)) ||
            p.width!=Wave::limit || PXIeRollingMapping(method)!=Wave::largeWindow ||
            !PXIeRollingWithin(&p,raw) || (q.next && !PXIeRollingWithin(&last,raw)) ||
            before>after || after>begin || begin>=end || before<latest ||
            wave.seek!=p.seek || wave.streamBlock!=p.ordinal || result.clockSteps!=15 ||
            result.ratio!=PXIeRollingRatio(method))
            return result.fail(record::Error::context);
        auto page=reinterpret_cast<uint8_t*>(q.header);
        if (paired()) {
            auto t=reinterpret_cast<PXIeRollingTransfers*>(page+PXIeRollingDMAOffset);
            auto interval=wave.progress;
            interval.index=q.next;
            interval.bytes=Wave::limit;
            if (t->format!=PXIeRollingFormat(method) || end>UINT64_MAX-started ||
                !PXIeRollingDMAValid(&interval,q.next,p.width,started+begin,started+end,wave.bus.masterUS))
                return result.fail(record::Error::context);
            t->slot[q.next%PXIeBulkSlots]=interval;
        }
        if (!q.next) {
            auto v=reinterpret_cast<PXIeRollingInfo*>(page+PXIeRollingInfoOffset);
            *v={PXIeStampAPI,registry,previous,method,round,uint32_t(PXIeRollingFront)|(loadMask<<26),centers,result.ratio,result.clockSteps};
        }
        auto v=reinterpret_cast<uint64_t*>(page+PXIeRingPage+
            (q.next%PXIeBulkSlots)*PXIeRollingSlotSize(method));
        v[0]=dma::pair(q.next,p.seek);
        v[1]=before;
        v[2]=after;
        v[3]=raw;
        v[4]=begin;
        v[5]=end;
        v[6]=dma::pair(q.acknowledged,result.status);
        v[7]=p.start;
        wave.meta(v+8);
        wave.details(v+24);
        __builtin_memcpy(v+PXIeRingWords,wave.payload,Wave::limit);
        // Count verified, published windows only. No extra device reads.
        if (wave.deferred53) {
            ++seekWaits;
            if (wave.discardedSeek) {
                ++confirmWaits;
                lastConfirmFrame=q.next+1;
                lastDiscarded=wave.discardedSeek;
                lastFirst=wave.firstSeek;
                lastSecond=wave.controller;
            }
        }
        latest=end;
        last=p;
        ++q.next;
        if (q.next-q.acknowledged>q.highWater) q.highWater=q.next-q.acknowledged;
        __atomic_store_n(&q.header->published,q.next,__ATOMIC_RELEASE);
        return true;
    }
    void finish(Journal &book,uint64_t *out,bool reported) {
        const bool closed=accepted && reported && stopHere() && q.next==q.acknowledged &&
            (!paired() || (q.launched && q.launchClosed && q.granted==q.next && q.highWater==1)) &&
            book.attempted==round && book.closed+1==round && book.rollingStop==previous &&
            stop>=raw && PXIeRollingWithin(&last,stop);
        if (closed) {
            book.rollingStop=stop;
            book.source=PXIeRingAfterFront;
            book.closed=round;
        }
        accepted=closed;
        out[0]=dma::pair(q.next,closed);
        out[1]=dma::pair(round,method);
        out[2]=previous;
        out[3]=first;
        out[4]=raw;
        out[5]=stop;
        out[6]=latest;
        out[7]=last.end;
        out[8]=dma::pair(q.highWater,q.acknowledged);
        out[9]=dma::pair(result.flags,result.clockSteps);
        out[10]=dma::pair(result.ratio,result.finalState);
        out[11]=readCount+result.reads;
        out[12]=writeCount+result.writes;
        out[13]=dma::pair(uint32_t(result.error),uint32_t(step));
        out[14]=dma::pair(result.errorAt,result.errorValue);
        out[15]=dma::pair(uint32_t(issue),result.code);
        __builtin_memcpy(q.header->summary,out,16*sizeof(*out));
        __atomic_store_n(&q.header->state,closed?PXIeRingDone:PXIeRingRejected,__ATOMIC_RELEASE);
    }
};

template<unsigned divisor>
struct RollingPair {
    static_assert(divisor==2500 || divisor==500 || divisor==125 || divisor==80 ||
                  divisor==50 || divisor==40 || (divisor>=36 && divisor<=38) || divisor==27 || divisor==25 || (divisor>=15 && divisor<=20) ||
                  (divisor>=8 && divisor<=10) || divisor==12);
    static constexpr int size=divisor<=50 ? PXIeSweep8M:PXIeSweep512K;
    using Wave=dma::WaveTransfer<true,false,true,false,2,false,true,size>;
    // The pool enforces every seek of one local lap. The next lap
    // receives newly allocated objects and cannot borrow a command.
    static constexpr unsigned limit=divisor<=50 ? PXIeEight200Count:PXIeTurn80Count;
    Transfer<Wave> items[2];
    bool seam(unsigned n,const PXIeRollingPath &path) const {
        const auto &current=items[n&1], &prior=items[(n&1)^1];
        if (!n) return !path.ordinal && !path.overlap;
        if (path.ordinal) return current.follows(prior);
        // The full head is sampled twice, including the 256-byte seam.
        return path.lap && !path.seek && path.overlap==Wave::limit &&
            prior.wave.streamBlock==PXIeRingStride/Wave::blockBytes+2 &&
            !prior.wave.seek && !__builtin_memcmp(current.wave.payload,prior.wave.payload,Wave::limit);
    }
};

template<class PCI,class Timer,unsigned divisor>
struct RollingRun {
    static constexpr auto layout=divisor<=125 ? record::Layout::bulkTurns:record::Layout::ring;
    // Single-only rates use explicit ticks, never a rounded ns period.
    static constexpr bool fractional=divisor<15 || divisor%5!=0;
    using Capture=record::Capture<PCI,Timer,true,true,layout,fractional ? 0:divisor*4/5,
                                  false,2,false,false,fractional ? divisor:0>;
    using Pair=RollingPair<divisor>;
    static_assert(Capture::rate==divisor);
    static constexpr bool canPair=divisor==2500 || divisor==500 || divisor==125 || divisor==50 || divisor==40 || (divisor>=36 && divisor<=38);
    Capture capture;
    launch::Path<Capture,true> tx;
    launch::Path<Capture,false> rx;
    RollingState &s;
    record::Result &r;
    Producer &q;
    Front<PCI,Timer> &front;
    uint64_t latched=0, post=0;
    // Pin I/O has its own fixed command set and never changes the ADC
    // controller's transaction counts. No pin access during bus mastering.
    ProbePulse square{};
    struct PinIO {
        PCI *pci;
        Timer &timer;
        Capture &c;
        bool cleaning=false;
        uint64_t cleanupStart=0;
        bool available() const {return !c.lost && __atomic_load_n(c.online,__ATOMIC_ACQUIRE);}
        bool get(uint32_t offset,uint32_t &v) {
            if (!available()) return false;
            v=UINT32_MAX;
            pci->MemoryRead32(c.bar,offset,&v);
            return v!=UINT32_MAX && available();
        }
        bool put(uint32_t offset,uint32_t value) {
            if (!ProbePulse::decoded(*this)) return false;
            pci->MemoryWrite32(c.bar,offset,value);
            return available();
        }
    };
    bool squareUpdate(bool closing=false) {
        const auto req=__atomic_load_n(&q.control->calibrationRequest,__ATOMIC_ACQUIRE);
        if (!closing && req && req!=0x50464931u) return false;
        if (!square.routed && (closing || !req)) return true;
        PinIO io{capture.pci,capture.timer,capture};
        if (closing || !req) {
            const bool ok=square.release(io,s.started);
            if (ok) {
                square=ProbePulse{};
                __atomic_store_n(&q.control->calibrationActive,0u,__ATOMIC_RELEASE);
            }
            return ok;
        }
        if (square.routed) return square.started && square.pins(io,true);
        if (!front.prepared || front.profile.loadMask || front.profile.acMask ||
            front.key()!=PXIeRollingFront || !square.pins(io,false)) return false;
        square.routed=true;
        if (!io.put(ProbePulse::pin,ProbePulse::drive) || !square.pins(io,true)) return false;
        square.started=true;
        if (!io.put(ProbePulse::counter,2) || !square.pins(io,true)) return false;
        __atomic_store_n(&q.control->calibrationActive,1u,__ATOMIC_RELEASE);
        return true;
    }
    RollingRun(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,RollingState &state,Front<PCI,Timer> &f):
        capture{pci,bar,timer,state.result,online},
        tx(capture,state.launch,nullptr),rx(capture,state.launch,nullptr),
        s(state),r(state.result),q(state.q),front(f) {}
    bool command(uint16_t expected) {
        uint16_t value=0xffff;
        capture.pci->ConfigurationRead16(4,&value);
        return value==expected || r.fail(record::Error::command);
    }
    bool set(uint16_t value) {
        capture.pci->ConfigurationWrite16(4,value);
        return command(value);
    }
    uint64_t now() const {return capture.timer.nowUS()-s.started;}
    bool timely() {
        return capture.available() &&
            (now()-s.latest<PXIeRollingWindowUS(s.method) || r.fail(record::Error::timeout));
    }
    // All waiting is with master disabled. A stopped or descheduled
    // reader has only the four CPU slots and a bounded grace period.
    bool ticket() {
        if (!q.launched || q.launchClosed || q.granted!=q.next || !command(2) ||
            PXIeDuoReleased(q.control)!=q.next || PXIeDuoOffer(q.header)!=q.next)
            return r.fail(record::Error::context);
        const auto requested=q.next+1;
        // No turn is published until the CPU has verified and released
        // the entire preceding payload. B cannot overlap A's DMA.
        for (;;) {
            if (!timely() || !s.observe()) return false;
            if (s.stopHere()) return true;
            if (q.acknowledged==q.next) {
                if (PXIeDuoOffer(q.header)==q.next)
                    __atomic_store_n(&q.header->offered,requested,__ATOMIC_RELEASE);
                else if (PXIeDuoReleased(q.control)==requested) {
                    q.granted=requested;
                    return true;
                }
            }
            const auto t=now();
            // Poll the CPU-only grant more often above 250 MB/s per board.
            // Do not change clock programming, bus polling or the lease.
            capture.timer.delayUS(divisor<40 ? 20:100);
            if (now()<=t) return r.fail(record::Error::timeout);
        }
    }
    bool wait(const PXIeRollingPath &p) {
        if (s.paired() && !ticket()) return false;
        const uint64_t target=p.ready+5120;
        const auto when=latched+(s.raw<target ? ((target-s.raw)*divisor*(capture.rollingInput ? 2:1)+9999)/10000:0);
        for (;;) {
            if (!timely() || !s.observe()) return false;
            if (s.stopHere()) return true;
            const auto t=now();
            if (t>=when && s.credit()) return true;
            const auto us=t<when ? when-t:1000u;
            capture.timer.delayUS(us>=2000 ? 2000u:uint32_t(us));
            if (now()<=t) return r.fail(record::Error::timeout);
        }
    }
    bool latch(uint64_t &before,bool startup) {
        using namespace record;
        if (!command(2)) return false;
        do {
            if (!timely()) return false;
            if (startup) ++s.startup;
            ++r.polls;
            if (!capture.put(0x20184,0x28) || !capture.get(0x201a0,r.state)) return false;
            // A rate change can expose 4 before the first rolling cursor.
            // Confirm once, without restarting acquisition. Only the resolved
            // observation enters history. Charge both physical latches.
            if (startup && !s.paired() && r.state==4 && !s.startupRelatch &&
                s.startup<PXIeStreamStartupPolls) {
                s.startupRelatch=s.startup;
                if (!capture.put(0x20184,8)) return false;
                capture.timer.pause();
                if (!timely() || !capture.put(0x20184,0x28) ||
                    !capture.get(0x201a0,r.state)) return false;
            }
            if (r.polls==1) r.first=r.state;
            if (r.state!=5 && (!startup || r.state!=3)) return r.fail(Error::state);
            r.observe();
            r.seen|=1u<<r.state;
            if (!capture.put(0x20184,8)) return false;
            if (r.state==5) {
                uint64_t cursor=0,records=0;
                before=now();
                if (!capture.counts(cursor,records)) return false;
                latched=now();
                if (records || cursor<=s.raw || (cursor&63u) || cursor<post ||
                    before<s.latest || latched<before || !timely()) return r.fail(Error::count);
                s.raw=cursor;
                if (!capture.get(0x201f8,r.status) || !record::inputMatches(r.status,s.loadMask))
                    return r.fail(Error::status);
                return true;
            }
            capture.timer.pause();
        } while (startup && s.startup+(s.startupRelatch!=0)<PXIeStreamStartupPolls);
        return r.fail(Error::timeout);
    }
    // The finite capture budgets still bound setup, each individual
    // cursor pair and cleanup. Only a verified window renews the lease.
    bool renew() {
        if (!timely() || !command(2) || r.error!=record::Error::none ||
            r.reads>Capture::readBudget || r.writes>Capture::writeBudget) return false;
        s.readCount+=r.reads;
        s.writeCount+=r.writes;
        r.reads=r.writes=0;
        capture.start=capture.timer.nowUS();
        return true;
    }
    template<class Fetch>
    bool acquire(Pair &pair,Fetch &fetch,bool &decoded) {
        using namespace record;
        s.step=Step::prepare;
        if constexpr (canPair) {
            if (s.paired()) {
                if (!launch::preparePulse(capture,s.launch,r,s.previous!=0)) return false;
            } else if (!capture.prepare()) return false;
        } else if (!capture.prepare()) return false;
        if (!front.apply()) {
            if (front.c.lost) capture.lost=true;
            return r.fail(Error::context);
        }
        if constexpr (divisor==15) if (!capture.accountSetup(front.setupUS)) return false;
        s.step=Step::arm;
        if (s.paired()) {
            if constexpr (canPair) {
                auto enter=[&](auto &path) {
                    path.page=PXIeDuoStartGates(q.control);
                    return path.select([]{return false;},&s.launch.streamSetup) &&
                           path.start([](unsigned){return false;},s.previous);
                };
                if (!s.observe() || !(s.source()?enter(tx):enter(rx)) || !s.saveStart(false))
                    return r.fail(Error::context);
                s.started=s.launch.arm;
            } else return r.fail(Error::context);
        } else {
            if (!squareUpdate()) return r.fail(Error::unsafe);
            s.started=capture.timer.nowUS();
            if (!capture.arm(0,0,s.previous)) return false;
        }
        // On a pair the backplane pulse must be fully released first.
        if (s.paired() && !squareUpdate()) return r.fail(Error::unsafe);
        s.step=Step::first;
        uint64_t before=0;
        if (!latch(before,true) || s.raw>=Pair::Wave::limit+64+PXIeStreamGuard ||
            (s.paired() && s.raw<s.launch.moving[2].raw) ||
            // After a short, slow Buffer the faster paired clock may
            // already have passed the old stop during the launch barriers.
            // Require the arm receipt with three zero latches followed by
            // three increasing latches. A single arm has no such proof.
            (s.previous && s.raw>=s.previous &&
             !(s.paired() && q.launched && s.launch.liveRearm && s.launch.ok(true))))
            return r.fail(Error::count);
        s.first=s.raw;
        const auto &bias=front.profile.bias;
        const uint32_t centerWord=bias[0][analog::center]|(uint32_t(bias[1][analog::center])<<16);
        for (;;) {
            const auto i=q.next;
            PXIeRollingPath p{};
            s.step=Step::pace;
            if (!PXIeRollingAt(s.method,i,&p) || !wait(p)) {
                if (r.error==Error::timeout) s.notePaceTimeout(now());
                return r.fail(Error::count);
            }
            if (s.stopHere()) break;
            if (!squareUpdate()) return r.fail(Error::unsafe);
            s.step=Step::cursor;
            if (!latch(before,false) || !PXIeRollingWithin(&p,s.raw) ||
                (i && !PXIeRollingWithin(&s.last,s.raw))) return r.fail(Error::count);
            if (!set(0)) return false;
            decoded=false;
            s.step=Step::begin;
            auto &b=pair.items[i&1];
            auto &w=b.wave;
            w.resetStreamWindow();
            w.rollingWindow=w.activeWindow=w.circular=true;
            w.resuming=i!=0 || r.rearmed;
            w.streamBlock=p.ordinal;
            w.seek=p.seek;
            if (!w.begin() || !timely()) return r.fail(Error::context);
            s.step=Step::transfer;
            const auto start=now();
            fetch(w);
            const auto end=now();
            s.step=Step::decode;
            if (!__atomic_load_n(capture.online,__ATOMIC_ACQUIRE) || !command(0) || !set(2))
                return false;
            decoded=true;
            if (!timely() || start>=end || start<latched) return r.fail(Error::timeout);
            s.step=Step::data;
            if (!w.circular || w.multiTurn || !b.dataOK(p.ordinal,i!=0 || r.rearmed)) {
                s.issue=b.issue(p.ordinal,i!=0 || r.rearmed);
                return r.fail(Error::context);
            }
            // Bracket every DMA with real latches. A scheduler delay
            // or fast writer can never make stale bytes look valid.
            uint64_t records=0;
            if (!capture.counts(post,records) || records || post<s.raw || !PXIeRollingWithin(&p,post))
                return r.fail(Error::count);
            s.step=Step::seam;
            if (!pair.seam(i,p)) return r.fail(Error::count);
            s.step=Step::publish;
            if (!timely() || !s.publish(w,p,before,latched,start,end,centerWord) || !renew())
                return r.fail(Error::context);
        }
        s.step=Step::finalCursor;
        if (!latch(before,false) || !PXIeRollingWithin(&s.last,s.raw))
            return r.fail(Error::count);
        s.step=Step::release;
        return true;
    }

    bool valid() const {
        const uint64_t n=q.next;
        if (!n || !s.stopHere() || r.error!=record::Error::none || r.code ||
            !r.attempted || !r.finished || r.flags!=live::required ||
            r.stage!=record::Stage::final || r.rearmed!=bool(s.previous) ||
            (r.handoff.fromBuffer ? !r.handoff.matches(r.initialRaw,r.initialRecords) :
                (r.initialRecords || (r.initialRaw && r.initialRaw!=s.previous))) ||
            r.before!=1 || r.state!=5 || r.finalState!=1 || (r.seen!=32 && r.seen!=40) ||
            r.clockSteps!=31 || r.ratio!=PXIeRollingRatio(s.method) ||
            !record::inputMatches(r.status,s.loadMask) || r.emitted || r.sources!=4 ||
            r.routeTrace!=15 || r.biasTrace!=PXIeStreamBiasProof || !front.ok() ||
            r.readyPolls<4+PXIeStreamBiasMinReads || r.event!=16 ||
            r.finalControl!=r.oldControl || r.finalEvent!=r.oldEvent ||
            r.stoppedMask!=dma::link::all || r.afterMask!=r.stoppedMask ||
            s.stop<s.raw || !PXIeRollingWithin(&s.last,s.stop)) return false;
        const unsigned confirmation=s.startupRelatch!=0;
        if (!s.startup || s.startupRelatch>s.startup || (confirmation && s.paired()) ||
            s.startup>PXIeStreamStartupPolls-confirmation || r.polls!=s.startup+n+1 ||
            r.changes!=(s.startup==1 ? 1u:2u) || r.history[0]!=(s.startup==1 ? 0x105u:0x103u) ||
            (s.startup>1 && r.history[1]!=((s.startup<<8)|5))) return false;
        // One post-DMA cursor per window in addition to the usual
        // startup, pacing, final and two stopped latches.
        const auto extraW=s.paired() ? (s.source()?25u:16u)+2*s.launch.activePolls:(capture.rollingInput==2 ? 1u:0u);
        const auto extraR=s.paired() ? (s.source()?66u:59u)+s.launch.activePolls:0;
        return (!s.paired() || (q.launchClosed && q.highWater==1 && q.granted==n &&
                    q.acknowledged==n && PXIeDuoOffer(q.header)==n+1)) &&
            s.writeCount+r.writes==50+2*n+1+PXIeStreamBiasWrites+2ull*(r.polls+r.idlePolls+confirmation)+extraW &&
            s.readCount+r.reads==92+5*(n+1)+4*n+r.polls+r.idlePolls+r.readyPolls+r.configPolls+confirmation+extraR;
    }
    template<class Fetch>
    void run(bool target,Pair &pair,Fetch fetch) {
        using namespace record;
        if (!r.begin()) return;
        r.rearmed=s.previous!=0;
        capture.start=capture.timer.nowUS();
        capture.clockPair=true;
        capture.rollingInput=PXIeRollingInput(s.method);
        if (!target || (s.paired() && !canPair) || PXIeRollingDivisor(s.method)!=divisor || !capture.available() || !command(0) ||
            q.next || q.stopping || !s.observe() || !front.ready() || s.loadMask>3 ||
            (s.loadMask && (s.paired() || __atomic_load_n(&q.control->calibrationRequest,__ATOMIC_ACQUIRE))) ||
            front.key()!=(uint32_t(PXIeRollingFront)|(s.loadMask<<26)) ||
            front.probeRequested || front.paired || front.gate.tag || front.profile.loadMask!=s.loadMask ||
            front.profile.acMask) r.fail(Error::context);
        else {
            bool decoded=set(2);
            const bool success=decoded && acquire(pair,fetch,decoded);
            if (!success) r.fail(Error::context);
            if constexpr (canPair) if (s.source()) tx.abortDrive();
            if (square.routed && (!decoded || !squareUpdate(true))) r.fail(Error::restore);
            if (decoded && !capture.lost && command(2)) {
                if (front.serial.uncertain) capture.serialTouched=false;
                capture.cleanup();
                if constexpr (canPair) if (s.paired()) {
                    auto leave=[&](auto &path) {
                        if (path.changed && !path.restore(q.next)) return false;
                        return !success || s.saveStart(true);
                    };
                    if (!(s.source()?leave(tx):leave(rx))) r.fail(Error::restore);
                }
                if (success && (r.flags&healthy)) {
                    uint64_t other=0,records=0;
                    if (!capture.counts(other,records) || records ||
                        !capture.counts(s.stop,records) || records || other!=s.stop ||
                        s.stop<s.raw || !PXIeRollingWithin(&s.last,s.stop)) r.fail(Error::count);
                }
            }
            if (front.r.attempted && (!decoded || capture.lost || !(r.flags&idle) ||
                !command(2) || !front.release())) r.fail(Error::restore);
            if (decoded ? set(0):command(0)) r.flags|=record::restored;
            else r.fail(Error::restore);
        }
        r.finished=true;
        r.stage=record::Stage::final;
        if (r.error==Error::none) s.step=Step::summary;
        if (!valid()) {r.fail(Error::context);return;}
        // Final credits are CPU-only and cannot postpone hardware cleanup.
        const auto begin=now();
        while (s.observe() && q.acknowledged!=q.next) {
            const auto at=now();
            if (at-begin>=PXIeRollingLeaseUS) {r.fail(Error::timeout);return;}
            capture.timer.delayUS(1000);
            if (now()<=at) {r.fail(Error::timeout);return;}
        }
        s.accepted=r.error==Error::none && q.acknowledged==q.next;
    }
};
} // namespace topaz::stream
