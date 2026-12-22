#include "stream_bus.hpp"
#include <thread>
#include <atomic>
#include <cstdlib>
using namespace topaz::stream;

struct Pair {
    std::unique_ptr<uint64_t[]> pages=std::make_unique<uint64_t[]>(PXIeRingBytes/8);
    PXIeRingHeader *h=reinterpret_cast<PXIeRingHeader*>(pages.get());
    PXIeRingControl ack{};
    Producer out{h,&ack};
    static constexpr uint64_t id=0x123;
};

enum Failure { none, lag, futureAck, pastAck, badStop, seam, badController, badDMA, late, wrongLimit, oldCounter, oldRecords, incomplete, excess, mixedSource, badTailPrefix, badTailCopy, badHeadCopy, badSuffix, overrun, badSeek, misalignedWord,constantData,invalidFinalController,firstTimeout,wrongAddress,shortTransfer,
                  residualCredit,missingPoll,wrongGate,invalidController,wrongFlags,unfinishedBus,inactiveWindow };
// Exercise the real seek/poll state machine. Leave both valid samples
// and the final controller state to the regular virtual bus.
struct SeekWindow:Window {
    bool defer=false;
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        Window::MemoryRead32(b,a,v);
        if (defer && a==0x21030 && seeks==3 && !stops && readyReads==1) {
            assert(cmd==2 && !grants && !issues && !starts);
            *v=0x53;
        }
    }
};
template<unsigned periodNS=1000,bool flow=false,bool multi=false,bool waiting=false>
static void run(unsigned selector,Failure failure=none,unsigned early=0,bool dump=false,
                Journal *shared=nullptr,bool keep=true,unsigned source=0,unsigned baseline=0) {
    const unsigned n=PXIeRingLimit(selector);
    Pair f;
    Controller c;
    c.ringMode=true;
    c.streamPeriodNS=periodNS;
    auto state=std::make_unique<Series<true,periodNS,flow,multi>>();
    auto &s=*state;
    Journal local;
    Journal &book=shared ? *shared:local;
    const unsigned round=book.closed+1;
    const uint64_t request=Journal::sequence(source,round);
    assert(!book.begin(f.out,f.id,selector,request^(1u<<PXIeRingSourceShift),source));
    assert(!book.begin(f.out,f.id,selector,request|(1ull<<42),source));
    assert(!book.begin(f.out,f.id,selector,Journal::sequence(4,round),4));
    assert(book.ready() && !book.begin(f.out,f.id,selector,uint64_t(round)+(1ull<<32)));
    assert(!book.begin(f.out,f.id,selector,round-1) && !book.begin(f.out,f.id,selector,round+1));
    assert(book.begin(f.out,f.id,selector,request,source) && !book.ready() && !book.begin(f.out,f.id,selector,round));
    s.priorRecordings=book.closed;
    s.previousStop=book.previous;
    s.finiteSource=book.source;
    s.priorFiniteRounds=source==3 ? 1:source;
    if (failure==mixedSource) s.priorFiniteRounds=0;
    c.initialRecords=failure==incomplete ? 1:failure==excess ? 3:baseline;
    c.initialBytes=(keep ? book.previous:0)+(failure==oldCounter ? 64:0);
    if (failure==oldRecords) {c.initialBytes=0; c.initialRecords=2;}
    s.requested=n+(failure==wrongLimit);
    s.producer=&f.out;
    unsigned copied=0;
    auto receive=[&]() {
        auto frame=PXIeRingRead(f.h,&f.ack,f.id,n,copied);
        assert(frame);
        assert(!PXIeRingRead(f.h,&f.ack,f.id+1,n,copied) && !PXIeRingRead(f.h,&f.ack,f.id,n+1,copied));
        assert(!PXIeRingRead(f.h,&f.ack,f.id,n,copied+1));
        const auto pos=flow ? PXIeFlowStart(copied):copied*step;
        const auto seek=pos%PXIeRingStride;
        assert(frame->progress[0]==pair(copied,seek));
        assert(frame->details[0]==pair(4095,1|((seek/128)<<9)));
        for (unsigned k=0;k<PXIeStreamWindowBytes/8;++k)
            for (unsigned j=0;j<4;++j)
                assert(uint16_t(frame->data[k]>>(16*j))==((pos/2+4*k+j)%73)<<6);
        if (dump) assert(fwrite(frame,sizeof(*frame),1,stdout)==1);
        assert(!PXIeRingAcknowledge(&f.ack,copied+1));
        assert(PXIeRingAcknowledge(&f.ack,copied));
        assert(!PXIeRingRead(f.h,&f.ack,f.id,n,copied) && !PXIeRingAcknowledge(&f.ack,copied));
        ++copied;
    };
    auto read=[&](RingWave &w) {
        const unsigned i=c.reads++;
        assert(PXIeRingCount(f.h)==i && !c.cmd && c.arm && c.armed==1 && !c.stopCommands);
        if (failure!=lag && i) receive();
        const uint32_t absolute=flow ? PXIeFlowStart(i):i*step;
        assert(w.multiTurn==multi && w.circular==flow && w.streamBlock==i && w.seek==absolute%PXIeRingStride && w.activeWindow && w.resuming==(i!=0 || book.closed!=0 || source!=0));
        SeekWindow d;
        d.defer=waiting && (i==0 || i==12 || i==70);
        if (d.defer && i==12) d.busyReads=5;
        d.initial=d.payloadBytes=PXIeStreamWindowBytes;
        d.stride=PXIeRingStride;
        d.seek=w.seek;
        d.lapBase=absolute-w.seek;
        if (flow) {
            if (failure==badSeek && i==PXIeFlowHead) w.seek=128;
            if ((failure==badTailPrefix && i==PXIeFlowTail) ||
                (failure==badTailCopy && i==PXIeFlowTail+1) ||
                (failure==badHeadCopy && i==PXIeFlowHead+1) ||
                (failure==badSuffix && i==PXIeFlowResume)) d.shift=true;
            if (i==2 && failure==overrun) c.time+=uint64_t(PXIeRingStride)*periodNS/8000;
        }
        if (i==66) {
            if (failure==seam) d.shift=true;
            if (failure==badController) d.endStatus=0x93;
            if (failure==badDMA) d.fault=1;
        }
        Test t(&d,7,d,d,w.bus,&w);
        t.run(true);
        assert(d.grants<=1 && d.issues<=1 && !d.cmd);
        if (waiting) {
            assert(w.ok() && w.seekProof() && w.deferred53==d.defer);
            assert(w.seekPolls==(d.defer && i==12 ? 6u:d.defer ? 2u:1u));
            uint64_t proof[16]{};
            w.details(proof);
            assert((proof[6]&65535)==(w.seekPolls|(d.defer ? 0x8000:0)));
        }
        if (!i) {
            switch (failure) {
            case misalignedWord: w.payload[127]|=1;break;
            case constantData: for (auto &q:w.payload) q=0;break;
            case invalidFinalController: w.finalController=0x93;break;
            case firstTimeout: c.time+=s.timeout;break;
            case wrongAddress: w.seek+=128;break;
            case shortTransfer: w.observed-=8;break;
            case residualCredit: w.finalCredit=8;break;
            case missingPoll: w.primePolls=0;break;
            case wrongGate: w.finalGate=0;break;
            case invalidController: w.controller=0x55;break;
            case wrongFlags: w.flags=0;break;
            case unfinishedBus: w.bus.finished=false;break;
            case inactiveWindow: w.activeWindow=false;break;
            default: break;
            }
        }
        if (i==3 && failure==futureAck) f.ack.copied=5;
        if (i==3 && failure==pastAck) f.ack.copied=0;
        if (i==3 && failure==badStop) f.ack.stop=7;
        if (i+1==early) PXIeRingStop(&f.ack);
        c.time+=failure==late ? s.timeout : 850;
    };
    Run task(&c,7,c,s,&c.available);
    task.run(true,read);
    uint64_t words[16]{};
    s.seal(words);
    if (s.accepted!=(failure==none)) {
        const auto &r=s.control;
        fprintf(stderr,"ring accepted=%u, failure=%d state=%u error=%u stage=%u %u/%u ready=%u rw=%u/%u\n",
                s.accepted,int(failure),r.state,unsigned(r.error),unsigned(r.failedAt),s.entered,s.completed,
                r.flags,r.reads,r.writes);
        abort();
    }
    assert(!c.cmd && !c.arm && c.armed<=1 && c.captures<=1 && !c.pulses);
    assert(f.out.next==s.completed && !memcmp(f.h->summary,words,sizeof(words)));
    const auto *open=s.openWindow();
    if (failure>=misalignedWord && failure<=inactiveWindow) {
        constexpr BlockIssue issues[]{
            BlockIssue::alignment,BlockIssue::constant,BlockIssue::controller,BlockIssue::none,
            BlockIssue::seek,BlockIssue::count,BlockIssue::extent,BlockIssue::polls,BlockIssue::gate,
            BlockIssue::controller,BlockIssue::transport,BlockIssue::link,BlockIssue::geometry};
        assert(s.entered==1 && !s.completed && !f.out.next && open==&s.block(0));
        assert(s.stepAtStop==(failure==firstTimeout ? Step::duration:Step::data));
        assert(open->issue(0,false)==issues[failure-misalignedWord]);
        ++s.entered;
        assert(!s.openWindow());
        --s.entered;
    } else if (failure==seam) {
        assert(s.stepAtStop==Step::seam && open && open->issue(s.completed,false)==BlockIssue::none);
    } else if (failure==lag) {
        assert(s.stepAtStop==Step::credit && !open);
    } else if (failure==futureAck || failure==pastAck || failure==badStop) {
        assert(s.stepAtStop==Step::publish && open && open->issue(s.completed,false)==BlockIssue::none);
    } else if (failure==none) {
        assert(!open && s.stepAtStop==Step::summary);
    }
    if (failure==none) {
        assert(f.h->divisor==5u*periodNS/4u && s.control.ratio==5u*periodNS/4u);
        assert(words[3]==pair(5u*periodNS/4u,1) && words[5]==pair(PXIeRingStride,s.timeout));
        assert(PXIeRingState(f.h)==PXIeRingDone && s.valid() && c.armed==1);
        unsigned expected=early ? early:n;
        if (flow) while (!PXIeFlowComplete(expected)) ++expected;
        assert(s.completed==expected && f.out.highWater==1 && s.requestedStop==(early && early<n));
        assert(!book.receipt(f.out,f.id,request));
        receive();
        assert(words[10]==pair(Journal::sequence(source,round-1),book.previous) &&
               f.h->trace[14]==c.initialBytes && f.h->trace[15]==baseline);
        assert(!book.receipt(f.out,f.id,request^0x100));
        assert(!book.receipt(f.out,f.id+1,request) && !book.receipt(f.out,f.id,request-1));
        assert(!book.receipt(f.out,f.id,request+1));
        Pair peer;
        assert(!book.receipt(peer.out,f.id,request) && !book.begin(peer.out,f.id,selector,round+1));
        for (unsigned j : {0u,1u,2u,10u}) {
            f.h->summary[j]^=1;
            assert(!book.receipt(f.out,f.id,request));
            f.h->summary[j]^=1;
        }
        if (flow) {
            for (unsigned j : {3u,5u,11u}) {
                f.h->summary[j]^=1;
                assert(!book.receipt(f.out,f.id,request));
                f.h->summary[j]^=1;
            }
            f.h->divisor=periodNS==1000 ? 6250:1250;
            assert(!book.receipt(f.out,f.id,request) && !s.valid());
            f.h->divisor=5*periodNS/4;
        }
        assert(book.receipt(f.out,f.id,request));
        book.finish(f.out);
        if (flow) {
            assert(!book.ready() && !book.begin(peer.out,f.id,PXIeRingFour,2));
            assert(s.matched==PXIeFlowMatches(s.completed) && PXIeFlowComplete(s.completed));
        }
        assert(book.attempted==book.closed && book.closed==round && book.previous==s.stop2);
        assert(!book.receipt(f.out,f.id,request) && !book.begin(peer.out,f.id,selector,round));
        assert(words[12]==pair(1,s.completed-1));
        assert(copied==s.completed && !PXIeRingRead(f.h,&f.ack,f.id,n,copied));
        if (dump) assert(fwrite(f.h,offsetof(PXIeRingHeader,duo),1,stdout)==1);
        ++s.points[0].after;
        s.points[0].raw=0;
        assert(!s.valid());
    } else {
        assert(PXIeRingState(f.h)==PXIeRingRejected && !PXIeRingRead(f.h,&f.ack,f.id,n,copied));
        assert(!book.receipt(f.out,f.id,request) && !book.ready());
        if (failure==oldCounter || failure==oldRecords || failure==incomplete || failure==excess || failure==mixedSource) assert(!c.armed && !c.reads);
        if (failure==lag) assert(c.reads==PXIeRingSlots && f.out.highWater==PXIeRingSlots);
        if (failure==wrongLimit) assert(!c.armed && !c.writes);
    }
    const unsigned access=c.io+c.writes;
    task.run(true,read);
    assert(c.io+c.writes==access);
}

static void race() {
    // An independent reader never gets a slot before or after its lifetime.
    Pair f;
    constexpr unsigned n=PXIeRingFourCount;
    assert(!f.out.begin(0,PXIeRingFour) && !f.out.begin(f.id,PXIeRingThirty+1));
    assert(f.out.begin(f.id,PXIeRingFour));
    std::thread reader([&](){
        for (unsigned i=0;i<n;++i) {
            while (PXIeRingCount(f.h)<=i) std::this_thread::yield();
            auto frame=PXIeRingRead(f.h,&f.ack,f.id,n,i);
            assert(frame && frame->progress[0]==pair(i,i*step));
            for (auto word:frame->data) assert(word==i+1);
            assert(PXIeRingAcknowledge(&f.ack,i));
        }
    });
    auto b=std::make_unique<RingBlock>();
    for (unsigned i=0;i<n;++i) {
        while (i-PXIeRingCopied(&f.ack)>=PXIeRingSlots-1) std::this_thread::yield();
        b->wave.seek=i*step;
        for (auto &word:b->wave.payload) word=i+1;
        assert(f.out.publish(i,*b,Point{}));
    }
    f.out.finish(true);
    reader.join();
    assert(PXIeRingCopied(&f.ack)==n);
}
// Derive every address from the logical byte interval, independently
// of the quotient and inverse mapping used by the transport.
static void turns() {
    constexpr uint32_t span=1u<<28, bytes=30720, window=30976;
    unsigned i=0,overlaps=0;
    uint32_t written=0;
    for (uint32_t block=0;block<46875;++block) {
        const auto begin=block*bytes, end=begin+bytes, next=(begin/span+1)*span;
        const bool crosses=end>next;
        assert(PXIeFlowPrefix(block)==i && PXIeFlowPhysical(block)==i);
        for (unsigned part=0;part<(crosses?4u:1u);++part,++i) {
            const auto raw=crosses ? (part<2 ? next-window:next):begin;
            assert(raw==PXIeFlowStart(i) && raw%span==PXIeFlowSeek(i) && raw%span+window<=span);
            const auto keep=!crosses ? bytes:part==1 ? next-begin:part==3 ? end-next:0;
            assert(PXIeFlowKeep(i)==keep && PXIeFlowPart(i)==(crosses ? part:4));
            if (keep) assert(raw+PXIeFlowSkip(i)==written);
            written+=keep;
            const auto ready=(crosses?next:begin)+window+64+4096;
            assert(PXIeFlowReady(i)==ready && !PXIeFlowWithin(i,ready-1,46890) &&
                PXIeFlowWithin(i,ready,46890) && !PXIeFlowWithin(i,raw+span-4096,46890));
            assert(bool(PXIeFlowWithin(i,ready,11722))==(i<11722));
            assert(bool(PXIeFlowComplete(i+1))==(!crosses || part==3));
            if (i && part!=2) {
                ++overlaps;
                assert(PXIeFlowOverlap(i)>0 && PXIeFlowOverlap(i)<=window &&
                    raw+PXIeFlowOverlap(i)==PXIeFlowStart(i-1)+window);
            } else assert(!PXIeFlowOverlap(i));
        }
        assert(PXIeFlowMatches(i)==overlaps && PXIeFlowLogical(i)==block+1);
    }
    assert(i==46890 && written==1440000000 && overlaps==46884 && PXIeFlowPrefix(46875)==i);
    assert(!PXIeFlowComplete(i+1) && PXIeFlowStart(i)==UINT32_MAX && !PXIeFlowKeep(i));
    assert(!PXIeFlowComplete(UINT32_MAX) && !PXIeFlowWithin(UINT32_MAX,1,46890));
    for (unsigned selector:{PXIeRing180,PXIeRing900}) {
        Pair test;
        assert(test.out.begin(test.id,selector) && test.out.available(0));
        test.h->limit=PXIeFlowLimit; assert(!test.out.available(0));
        test.h->limit=PXIeLongFlowLimit; assert(test.out.available(0));
        test.h->divisor=selector==PXIeRing180 ? 6250:1250;
        assert(!test.out.available(0));
    }
}
// Reproduce the unpublished seek of v198 without starting an ADC.
static void checkSeek53() {
    struct Bus:Window {
        unsigned at=0,again=0;
        void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
            Window::MemoryRead32(b,a,v);
            if (a!=0x21030 || seeks!=3 || stops || *v==UINT32_MAX) return;
            assert(cmd==2 && !grants && !issues && !starts);
            if (readyReads==at || readyReads==again) *v=0x53;
        }
    };
    for (unsigned first:{0xd3,0x13,0x93}) for (unsigned second:{0xd3,0x13,0x93}) {
        for (unsigned n=0;n<7;++n) {
            Bus d;
            RingWave w;
            w.streamBlock=278;
            w.activeWindow=w.resuming=true;
            d.seek=w.seek=w.streamBlock*PXIeStreamBlockBytes;
            d.initial=d.payloadBytes=PXIeStreamWindowBytes;
            d.stride=PXIeRingStride;
            d.reg(0x24800)=0x402;
            d.at=n==2 ? 2:1;
            d.again=n==1 ? 2:n==3 ? 3:0;
            d.seekStatus=first;
            d.confirmStatus=second;
            if (n==4) d.endStatus=0x53;
            if (n==5) d.fault=24;
            if (n==6) d.busyReads=256;
            assert(w.begin());
            Test t(&d,7,d,d,w.bus,&w);
            t.run(true);
            assert(!d.cmd && d.seeks==3 && !w.seekReady(0x53));
            if (!n) {
                assert(w.qualified() && w.seekPolls==2 && w.firstSeek==second && w.controller==first);
                assert(d.grants==1 && d.issues==1 && d.starts==1);
                uint64_t proof[16]{};
                w.details(proof);
                assert(w.deferred53 && (proof[6]&65535)==0x8002);
                assert((proof[6]>>16)==(first*65536+second));
                w.seekPolls=1;
                assert(!w.ok());
                w.seekPolls=257;
                assert(!w.ok());
                w.seekPolls=2;
                w.activeWindow=false;
                assert(!w.ok());
            } else {
                assert(!w.ok());
                if (n!=4) assert(!d.grants && !d.issues && !d.starts);
            }
        }
    }
    std::puts("Active seek: 9 transitions with fresh confirmation, 54 rejections, one seek each");
}

int main(int argc,char **argv) {
    if (argc==2 && !strcmp(argv[1],"--seek-53")) {checkSeek53();return 0;}
    static_assert(sizeof(LongSession)<300000 && PXIeRingSlots*PXIeRingSlotBytes==2097152);
    if (argc==2 && !strcmp(argv[1],"--flow-180")) {
        run<1000,true,true>(PXIeRing180,none,0,true);
        return 0;
    }
    if (argc==2 && !strcmp(argv[1],"--flow-900")) {
        run<5000,true,true>(PXIeRing900,none,0,true);
        return 0;
    }
    if (argc==2 && !strcmp(argv[1],"--flow-last-turn")) {
        run<5000,true,true>(PXIeRing900,none,43704,true);
        return 0;
    }
    if (argc==2 && !strcmp(argv[1],"--flow-multi")) {
        turns();
        for (auto bad:{wrongLimit,lag,futureAck,pastAck,badStop,badController,badDMA,late,overrun}) {
            run<1000,true,true>(PXIeRing180,bad);
            run<5000,true,true>(PXIeRing900,bad);
        }
        run<1000,true,true>(PXIeRing180);
        run<5000,true,true>(PXIeRing900);
        run<1000,true,true>(PXIeRing180,none,17480);
        run<5000,true,true>(PXIeRing900,none,43704);
        puts("Five turns: two full captures, two interrupted boundaries and 18 controller failures verified.");
        return 0;
    }
    if (argc==2 && !strcmp(argv[1],"--flow")) {
        run<1000,true>(PXIeRingFortyFive,none,0,true);
        return 0;
    }
    if (argc==2 && !strcmp(argv[1],"--flow-stop")) {
        run<1000,true>(PXIeRingFortyFive,none,PXIeFlowHead,true);
        return 0;
    }
    if (argc==2 && !strcmp(argv[1],"--flow-faults")) {
        for (auto bad:{lag,futureAck,pastAck,badStop,seam,badController,badDMA,late,wrongLimit,
                      badTailPrefix,badTailCopy,badHeadCopy,badSuffix,overrun,badSeek})
            run<1000,true>(PXIeRingFortyFive,bad);
        for (unsigned end:{1u,7800u,PXIeFlowTail-1u,PXIeFlowTail+0u,PXIeFlowTail+1u,
                           PXIeFlowHead+0u,PXIeFlowHead+1u,PXIeFlowResume+0u,PXIeFlowResume+1u})
            run<1000,true>(PXIeRingFortyFive,none,end);
        puts("45 s: 15 faults, 9 stops and deferral across four independent boundary reads");
        return 0;
    }
    if (argc==2 && !strcmp(argv[1],"--marked-seeks")) {
        run<1000,false,false,true>(PXIeRingFour,none,71,true);
        return 0;
    }
    if (argc==2 && !strcmp(argv[1],"--fixture")) {
        run(PXIeRingFour,none,71,true);
        return 0;
    }
    if (argc==2 && !strcmp(argv[1],"--again")) {
        Journal book;
        run(PXIeRingFour,none,71,false,&book);
        run(PXIeRingFour,none,71,true,&book);
        return 0;
    }
    if (argc==2 && !strcmp(argv[1],"--d750")) {
        run<600>(PXIeRingThree,none,0,true);
        return 0;
    }
    if (argc==2 && !strcmp(argv[1],"--d750-stop")) {
        run<600>(PXIeRingEighteen,none,65,true);
        return 0;
    }
    if (argc==2 && !strcmp(argv[1],"--d750-long")) {
        run<600>(PXIeRingEighteen,none,0,true);
        return 0;
    }
    if (argc==2 && !strcmp(argv[1],"--quick")) {
        run<400>(PXIeRingOne,none,0,true);
        return 0;
    }
    if (argc==2 && !strcmp(argv[1],"--slow")) {
        run<10000>(PXIeRing300,none,1111,true);
        return 0;
    }
    if (argc==2 && !strcmp(argv[1],"--full-slow")) {
        run<10000>(PXIeRing300,none,0,true);
        return 0;
    }
    if (argc==2 && !strcmp(argv[1],"--depth")) {
        run(PXIeRingFour,none,71,true,nullptr,true,3,2);
        return 0;
    }
    race();
    for (unsigned source:{1u,2u,3u}) {
        for (unsigned baseline:{0u,2u}) {
            Journal prior;
            run(PXIeRingFour,none,71,false,&prior,true,source,baseline);
            assert(prior.ready() && prior.source==source && !prior.accepts(0));
            Pair next;
            assert(!prior.begin(next.out,next.id,PXIeRingFour,2,0));
            run<2000>(PXIeRingEight,none,7,false,&prior,true,source);
            run<4000>(PXIeRingSixteen,oldRecords,7,false,&prior,true,source);
            assert(!prior.ready());
        }
        for (auto bad:{incomplete,excess,oldCounter,mixedSource})
            run(PXIeRingFour,bad,7,false,nullptr,true,source);
    }
    run(PXIeRingFour,oldRecords,1);
    puts("Transition: prior finite, repeated and shared depth, reset or two records, wrong source and stale tail checked");
    Journal history;
    for (unsigned round=1;round<=PXIeRingRounds;++round)
        run(PXIeRingFour,none,round==1 ? 1042:round,false,&history,round!=3);
    assert(!history.ready());
    for (auto bad:{misalignedWord,constantData,invalidFinalController,firstTimeout,wrongAddress,shortTransfer,
                  residualCredit,missingPoll,wrongGate,invalidController,wrongFlags,unfinishedBus,inactiveWindow})
        run<600>(PXIeRingThree,bad);
    puts("Stream stop: 13 first-window failures at divisor 750, no published slot");
    for (auto fault:{oldCounter,oldRecords}) {
        Journal book;
        run(PXIeRingFour,none,9,false,&book);
        run(PXIeRingTen,fault,2,false,&book);
        assert(!book.ready() && book.attempted==2 && book.closed==1);
    }
    for (unsigned wrong:{64u,12345u,PXIeRingStride+0u,50000001u}) {
        Journal invalid{1,1,wrong};
        assert(!invalid.ready());
    }
    puts("Rearm: 16 rounds, retained and reset cursor, exact receipts, stale tokens and failed rounds checked");
    for (auto bad:{lag,futureAck,pastAck,badStop,seam,badController,badDMA,late,wrongLimit})
        run(PXIeRingFour,bad);
    for (unsigned end:{1u,2u,63u,64u,65u,273u,547u,1042u}) run(PXIeRingFour,none,end);
    for (unsigned code:{PXIeRingFour,PXIeRingTen,PXIeRingThirty}) run(code);
    for (auto bad:{lag,futureAck,pastAck,badStop,seam,badController,badDMA,late,wrongLimit})
        run<10000>(PXIeRing300,bad);
    Journal mixed;
    run<2000>(PXIeRingEight,none,0,false,&mixed);
    run<4000>(PXIeRingSixteen,none,0,false,&mixed);
    run<10000>(PXIeRingForty,none,0,false,&mixed);
    run(PXIeRingFour,none,67,false,&mixed);
    run<2000>(PXIeRingSixty,none,0,false,&mixed);
    run<4000>(PXIeRing120,none,0,false,&mixed);
    run<10000>(PXIeRing300,none,0,false,&mixed);
    run<400>(PXIeRingOne,none,0,false,&mixed);
    run<400>(PXIeRingTwo,none,0,false,&mixed);
    run<400>(PXIeRingTwelve,none,0,false,&mixed);
    run<5000>(PXIeRingTwenty,none,0,false,&mixed);
    run<5000>(PXIeRing150,none,0,false,&mixed);
    run<600>(PXIeRingThree,none,0,false,&mixed);
    run<600>(PXIeRingEighteen,none,0,false,&mixed);
    assert(mixed.closed==14 && mixed.ready());
    static_assert(PXIeRingThree==PXIeRingDuo150+1 && PXIeRingEighteen==PXIeRingThree+1);
    for (auto selector:{PXIeRingThree,PXIeRingEighteen}) {
        const auto n=PXIeRingLimit(selector);
        assert(PXIeRingDivisor(selector)==750 && !PXIeDuoSelector(selector) && !PXIeDuoShape(750,n));
        for (auto bad:{lag,futureAck,pastAck,badStop,seam,badController,badDMA,late,wrongLimit})
            run<600>(selector,bad);
        for (unsigned end:{1u,63u,64u,65u,n-1}) run<600>(selector,none,end);
    }
    for (auto bad:{lag,futureAck,pastAck,badStop,seam,badController,badDMA,late,wrongLimit})
        run<5000>(PXIeRingTwenty,bad);
    for (unsigned end:{1u,63u,64u,65u,1041u}) run<5000>(PXIeRingTwenty,none,end);
    for (auto bad:{lag,futureAck,pastAck,badStop,seam,badController,badDMA,late,wrongLimit})
        run<400>(PXIeRingTwelve,bad);
    for (unsigned end:{1u,63u,64u,65u,651u}) run<400>(PXIeRingOne,none,end);
    for (uint32_t bad:{0u,uint32_t(PXIeRingCommit),PXIeRingLast+1u,0xffffffffu})
        assert(!PXIeRingPeriodNS(bad) && !PXIeRingLimit(bad));
    puts("Ring: 7 periods, 16 durations through 300 s, mixed starts, bounded copy, stop and bad DMA checked");
}

