#include "stream_preset_bus.hpp"
#include <cstdlib>
#include <string>
using namespace topaz::stream;

enum DuoFault { duoGood, duoStale, duoForward, duoFutureAck, duoStopZero, duoMissing, duoWithdraw, duoAbortGrant, duoChanged, duoOverlap, duoPartial, duoCorruptTail, duoCorruptHead };

template<unsigned period=2000,bool flow=false,bool multi=false>
struct Card : PresetBus {
    bool conditioned=false;
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        if (conditioned) PresetBus::MemoryRead32(b,a,v);
        else Controller::MemoryRead32(b,a,v);
    }
    unsigned count=0;
    std::unique_ptr<uint64_t[]> pages=std::make_unique<uint64_t[]>(PXIeRingBytes/8);
    PXIeRingHeader *header=reinterpret_cast<PXIeRingHeader*>(pages.get());
    PXIeRingControl control{};
    Producer out{header,&control};
    Journal journal{};
    using State=Series<true,period,flow,multi>;
    std::unique_ptr<State> recording=std::make_unique<State>();
    uint64_t releaseAt=0;
    unsigned copied=0,early=0;
    uint64_t id=0,armGrant=0;
    FILE *file=nullptr;
    DuoFault problem=duoGood;

    uint32_t frozen=0;
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        const bool before=arm;
        if (conditioned) PresetBus::MemoryWrite32(b,a,v);
        else Controller::MemoryWrite32(b,a,v);
        // A host stop can arrive while the next time slot is already
        // open. Freeze the simulated writer cursor when STOP takes effect.
        if (before && !arm) frozen=64+uint32_t(((time-epoch)*8000/streamPeriodNS)&~63ull);
        if (a==0x21098 && v==1 && armed && !arm && frozen) reg(0x2109c)=frozen;
    }
    void drain() {
        if (copied==PXIeRingCount(header)) return;
        assert(copied+1==PXIeRingCount(header));
        const auto *f=PXIeRingRead(header,&control,id,count,copied);
        assert(f && f->progress[5]==copied && f->progress[6]==out.armedAt && f->progress[7]==out.armReturned);
        assert(f->progress[0]==pair(copied,flow ? PXIeFlowSeek(copied):copied*step) && out.armReturned>=out.armedAt && out.armedAt);
        if (file) assert(fwrite(f,sizeof(*f),1,file)==1);
        assert(PXIeRingAcknowledge(&control,copied));
        ++copied;
    }
    void delayUS(unsigned us) {
        if (conditioned) PresetBus::delayUS(us);
        else Controller::delayUS(us);
        const unsigned n=PXIeDuoOffer(header);
        if (us!=100 || !n || PXIeDuoReleased(&control)==n) return;
        assert(!cmd || cmd==2);
        assert(!PXIeDuoRelease(header,&control,id,n+1,period*5/4,count));
        assert(!PXIeDuoRelease(header,&control,id+1,n,period*5/4,count));
        if (n>2 && copied<n-2) assert(!PXIeDuoRelease(header,&control,id,n,period*5/4,count));
        // The host holds the first ticket on both endpoints until the
        // slower relay path has also settled. Model the common release
        // before applying the independent host scheduling delay.
        if (n==1 && time<armGrant) return;
        if (n==1) {
            const auto divisor=header->divisor;
            assert(out.pairMatches());
            header->divisor=divisor==1250 ? 2500:1250;
            assert(!out.pairMatches());
            assert(!PXIeDuoRelease(header,&control,id,1,period*5/4,count));
            header->divisor=divisor;
            header->limit=count==PXIeRingMaxCount ? PXIeRingFourCount:PXIeRingMaxCount;
            assert(!out.pairMatches());
            assert(!PXIeDuoRelease(header,&control,id,1,period*5/4,count));
            header->limit=count;
            assert(out.pairMatches());
        }
        if (n==1 && problem==duoStopZero) { PXIeRingStop(&control); return; }
        if (n==3 && problem==duoStale) { control.released=1; return; }
        if (n==4 && problem==duoMissing) return;
        if (n==4 && problem==duoAbortGrant) { PXIeDuoCancel(&control); return; }
        if (n==4 && problem==duoForward) { control.released=5; return; }
        if (n==4 && problem==duoFutureAck) { control.copied=4; return; }
        if constexpr (flow) {
            // The simulated boards run separately. Allocate alternating
            // 1.2 ms host slots even for the repeated reads at a turn.
            if (n>=2) {
                const uint64_t at=epoch+((uint64_t(PXIeFlowPace(n-2)+step)/8+1400)*period+999)/1000;
                const uint64_t next=std::max(at,releaseAt+2400);
                if (time<next) return;
                releaseAt=next;
            }
        }
        drain();
        if (early && copied==early) { PXIeRingStop(&control); return; }
        assert(PXIeDuoRelease(header,&control,id,n,period*5/4,count));
        assert(!PXIeDuoRelease(header,&control,id,n,period*5/4,count));
    }
    void run(unsigned board,DuoFault fault,unsigned limit=0,FILE *sink=nullptr,
             unsigned mv=0,unsigned band=20,unsigned option=0,unsigned method=PXIeRingDuoEight,
             unsigned mv1=0,unsigned band1=0) {
        conditioned=mv!=0;
        Front<Card,Card> front(this,7,*this,&available);
        if (conditioned) {
            auto cal=withBands(tableFixture());
            if (option) cal=terminatedBands(cal);
            auto sweep=frontCheck(cal,mv,band,mv1,band1);
            serial.spanMV=mv;
            serial.bandMHz=band;
            serial.span1MV=mv1;
            serial.band1MHz=band1;
            serial.loadMask=option>>10;
            assert(front.resolve(&cal,&sweep,option));
            assert(front.key()==(sweep.profile.key()|(option<<16)));
        }
        ringMode=true;
        streamPeriodNS=period;
        id=0x721+board;
        const unsigned skew=board*(flow ? 1200u:2300u);
        time=10000000+skew+journal.closed*25000000ull;
        initialBytes=board ? 0:journal.previous;
        if ((option && sink) || (flow && conditioned)) armGrant=10120000+skew;
        problem=fault;
        early=limit;
        file=sink;
        count=PXIeRingLimit(method);
        assert(count && PXIeDuoSelector(method) && PXIeRingPeriodNS(method)==period);
        assert(PXIeDuoShape(PXIeRingDivisor(method),count) && early<count);
        assert(flow==bool(PXIeFlowSelector(method)) && multi==(count==PXIeLongFlowLimit));
        assert(!early || (problem==duoPartial)==!PXIeDuoBoundary(count,early));
        assert(!journal.begin(out,id,method,Journal::sequence(1,1),1));
        assert(!journal.begin(out,id,method,2));
        unsigned origin=conditioned ? PXIeRingAfterFront:0;
        const auto sequence=Journal::sequence(origin,journal.closed+1)|(option<<16)|(uint64_t(journal.previous)<<32);
        if (option) {
            assert(!pxieTomicDuoTagValid(option,PXIeDuoPositionAPI-1));
            assert(!journal.begin(out,id,method,sequence,origin,true));
            assert(!journal.begin(out,id,method,sequence^(1ull<<31),origin,true,option));
            assert(!journal.begin(out,id,method,sequence,origin,true,option^0x100));
            assert(!journal.begin(out,id,method,sequence&65535u,origin,true,option));
        }
        assert(!journal.begin(out,id,method,sequence,origin,!conditioned));
        assert(!journal.begin(out,id,method,conditioned?1:0x401,origin,conditioned));
        assert(journal.begin(out,id,method,sequence,origin,conditioned,option,0,conditioned ? front.key():0));
        assert(header->duo==1 && out.duo && !PXIeDuoRelease(header,&control,id,1,period*5/4,count));
        auto &s=*recording;
        s.producer=&out;
        s.previousStop=journal.previous;
        s.priorRecordings=journal.closed;
        s.finiteSource=origin;
        s.requested=count;
        auto transfer=[&](RingWave &w) {
            if (conditioned) assert(seenAtArm==activity && activity==front.atArm && front.phase==3 && observations==2);
            assert(!cmd && reads==copied && reads<count && arm && armed==1);
            const unsigned absolute=flow ? PXIeFlowStart(reads):reads*step;
            assert(out.granted==reads+2 && w.streamBlock==reads && w.seek==absolute%PXIeRingStride);
            assert(w.circular==flow && w.multiTurn==multi);
            Window d;
            d.secondBoard=board==1;
            d.initial=d.payloadBytes=PXIeStreamWindowBytes;
            d.stride=PXIeRingStride;
            d.seek=w.seek;
            d.lapBase=absolute-w.seek;
            if (reads==PXIeFlowTail+1 && problem==duoCorruptTail) d.shift=true;
            if (reads==PXIeFlowTail+3 && problem==duoCorruptHead) d.shift=true;
            if (reads==5 && problem==duoOverlap) d.shift=true;
            Test t(&d,7,d,d,w.bus,&w);
            t.run(true);
            assert(!d.cmd && d.grants==1 && d.issues==1);
            if (reads==3 && problem==duoWithdraw) PXIeDuoCancel(&control);
            if (reads==4 && problem==duoChanged) control.released+=1;
            ++reads;
            time+=850;
        };
        Run task(this,7,*this,s,&available);
        if (conditioned) task.front=&front;
        task.run(true,transfer);
        if (armGrant) assert(out.armedAt>=armGrant && out.armedAt-armGrant<500);
        if (conditioned) {
            assert(front.ok() && !arm && observations==3 && serial.codes[0]==0x8000 && serial.codes[1]==0x8000);
        }
        uint64_t words[16]{};
        s.seal(words);
        assert(!cmd && !arm && armed<=1 && !pulses && !journal.ready());
        if (problem==duoGood) {
            if (!s.accepted) {
                fprintf(stderr,"duo failure %u stage %u readout %u/%u, polls %u, time %llu\n",
                    unsigned(s.control.error),unsigned(s.control.failedAt),s.completed,reads,
                    s.control.polls,(unsigned long long)time);
            }
            assert(s.accepted && s.valid() && PXIeRingState(header)==PXIeRingDone);
            drain();
            assert(out.next==copied && copied==(early ? early:count) && out.highWater==1);
            assert(s.requestedStop==bool(early) && out.granted==copied+1);
            assert(journal.receipt(out,id,sequence) && !journal.receipt(out,id+1,sequence) &&
                   !journal.receipt(out,id,conditioned?1:0x401));
            if (option) {
                assert(!journal.receipt(out,id,sequence&65535));
                assert(!journal.receipt(out,id,sequence^(1u<<26)));
                out.heldTag^=1;
                assert(!journal.receipt(out,id,sequence));
                out.heldTag^=1;
            }
            if constexpr (flow) {
                assert(out.flowMatches() && journal.circular && journal.paired);
                assert(s.matched==PXIeFlowMatches(copied));
                const unsigned wrong=!multi ? PXIeRingFortyFive : period==1000 ? PXIeRing180:PXIeRing900;
                out.flowSelector=wrong;
                assert(!out.flowMatches() && !out.pairMatches() && !journal.receipt(out,id,sequence));
                out.flowSelector=method;
                out.pairedSelector=wrong;
                assert(!out.flowMatches() && !out.pairMatches() && !journal.receipt(out,id,sequence));
                out.pairedSelector=method;
                header->duo=0;
                assert(!out.flowMatches() && !journal.receipt(out,id,sequence));
                header->duo=1;
                header->summary[1]^=1;
                assert(!journal.receipt(out,id,sequence));
                header->summary[1]^=1;
                assert(journal.receipt(out,id,sequence));
            }
            if (journal.closed) {
                assert(!journal.receipt(out,id,sequence^(64ull<<32)));
                ++out.duoPrior;
                assert(!journal.receipt(out,id,sequence));
                --out.duoPrior;
                out.duoStop^=64;
                assert(!journal.receipt(out,id,sequence));
                out.duoStop^=64;
                assert(journal.receipt(out,id,sequence));
            }
            const auto pending=journal;
            journal.finish(out);
            if (journal.duoReady()) {
                // The shared stop can land between the last DMA page and
                // the receipt. Both snapshots close, only one can rearm.
                assert(!pending.canMap() && pending.duoSeries && pending.attempted==journal.closed);
                PXIeRingControl late=control;
                PXIeRingStop(&late);
                auto stopped=out;
                stopped.control=&late;
                auto closed=pending;
                closed.finish(stopped);
                assert(!closed.duoReady() && !closed.canMap());
                assert(closed.closed==journal.closed && closed.previous==journal.previous);
            }
            assert(!journal.ready() && !journal.receipt(out,id,sequence));
            Card fresh;
            assert(!journal.begin(fresh.out,id,PXIeRingEight,2));
            if (file) assert(fwrite(header,sizeof(*header),1,file)==1);
            if (file && conditioned) {
                const auto &p=front.profile;
                const uint64_t values[]={front.key(),p.bias[0][analog::center],p.bias[1][analog::center],
                    p.cap[0],p.cap[1],front.serial.commands,front.serial.writes,front.armEvidence(),front.r.readyPolls,
                    front.serial.spent,front.setupUS,front.releaseUS,front.checks,front.termination()};
                assert(fwrite(values,sizeof values,1,file)==1);
            }
        } else {
            assert(!s.accepted && !journal.receipt(out,id,sequence) && PXIeRingState(header)==PXIeRingRejected);
            assert(reads==(problem==duoPartial ? early:problem==duoCorruptTail ? PXIeFlowTail+2:
                          problem==duoCorruptHead ? PXIeFlowTail+4:
                          problem==duoStopZero ? 0u:problem==duoStale ? 1u:
                          problem==duoWithdraw ? 4u:problem==duoChanged ? 5u:problem==duoOverlap ? 6u:2u));
        }
    }
};

template<unsigned ns,bool flow=false,bool multi=false> void duration(const char *folder,unsigned seconds,unsigned selector,bool full=false,unsigned stopAt=0) {
    for (unsigned board=0;board<2;++board) {
        const bool conditioned=seconds!=40 && seconds!=60 && seconds!=10;
        const unsigned mv=conditioned ? (board ? 2000u:1000u):0;
        const unsigned mhz=board?300:175;
        const auto preset=pxieTomicLivePreset(mv,mhz);
        const auto key=conditioned ? (board ? pxieTomicManualKey(preset,3,-4,2,2):pxieTomicManualKey(preset,-2,1,1,1)):0;
        std::string path;
        if (folder) path=std::string(folder)+"/time"+std::to_string(seconds)+(board?"B.bin":"A.bin");
        auto file=folder ? fopen(path.c_str(),"wbx"):nullptr;
        assert(!folder || file);
        const unsigned mv1=seconds==120 || seconds==30 ? (board ? 100u:50000u):0;
        const unsigned band1=seconds==120 || seconds==30 ? (board ? 175u:20u):0;
        Card<ns,flow,multi>().run(board,duoGood,full ? stopAt:4,file,mv,mhz,key>>16,selector,mv1,band1);
        if (file) assert(!fclose(file));
        if (!full) Card<ns,flow,multi>().run(board,duoGood,0,nullptr,mv,mhz,key>>16,selector,mv1,band1);
    }
    Card<ns,flow,multi>().run(0,duoMissing,0,nullptr,0,20,0,selector);
    Card<ns,flow,multi>().run(1,duoWithdraw,0,nullptr,1000,175,0,selector);
}

static void turns() {
    static_assert(PXIeRingDuoFortyFive==0x3f023 && PXIeRingDuo180==0x3f024 && PXIeRingDuo900==0x3f025);
    unsigned cases=0;
    for (unsigned limit:{PXIeFlowLimit,PXIeLongFlowLimit}) {
        for (unsigned copied=0;copied<=limit+1;++copied) {
            bool ok=copied && copied<=limit;
            for (unsigned i=1;i<=5;++i) {
                const unsigned edge=i*PXIeRingStride/PXIeStreamBlockBytes+3*(i-1);
                if (copied>edge && copied<edge+4) ok=false;
            }
            assert(bool(PXIeDuoBoundary(limit,copied))==ok);
            ++cases;
        }
    }
    assert(!PXIeDuoShape(500,PXIeFlowLimit) && !PXIeDuoShape(6250,PXIeFlowLimit) &&
           !PXIeDuoShape(2500,PXIeLongFlowLimit) && !PXIeDuoBoundary(0xffffffffu,1));
    for (unsigned selector=PXIeRingFour;selector<=PXIeRingLast;++selector) {
        const bool duoFlow=PXIeDuoSelector(selector) && PXIeFlowSelector(selector);
        const bool expected=(selector>=PXIeRingDuoFortyFive && selector<=PXIeRingDuo900) ||
            selector==PXIeRingDuoStart900 || selector==PXIeRingDuoGate900;
        assert(duoFlow==expected);
    }
    using Board=Card<1000,true>;
    for (unsigned i=0;i<=4;++i)
        Board().run(0,i>0 && i<4 ? duoPartial:duoGood,PXIeFlowTail+i,nullptr,0,20,0,PXIeRingDuoFortyFive);
    for (DuoFault fault:{duoCorruptTail,duoCorruptHead})
        Board().run(1,fault,0,nullptr,0,20,0,PXIeRingDuoFortyFive);
    for (unsigned i=1;i<=5;++i)
        Card<5000,true,true>().run(1,duoPartial,PXIeFlowBoundary(i)+2,nullptr,0,20,0,PXIeRingDuo900);
    printf("Duo circular recording: %u stop boundaries, all five partial turns and two seam faults checked\n",cases);
}

static void series(const char *folder) {
    using Board=Card<5000>;
    constexpr unsigned selector=PXIeRingDuoTwenty;
    constexpr unsigned source=PXIeRingAfterFront;
    static_assert(PXIeDuoRepeatLimit==4);
    for (unsigned board=0;board<2;++board) {
        Journal last;
        for (unsigned round=1;round<=PXIeDuoRepeatLimit;++round) {
            Board c;
            c.journal=last;
            assert(c.journal.canMap() && c.journal.ready()==(round==1));
            // Only the exact next round in the original service may consume
            // a fresh producer. No failed preflight can spend a turn.
            const uint64_t id=0x721+board;
            const uint64_t request=Journal::sequence(source,round)|(uint64_t(last.previous)<<32);
            auto reject=[&](uint64_t n,unsigned method,unsigned key,uint64_t identity,unsigned role=0) {
                assert(!c.journal.begin(c.out,identity,method,n,source,true,0,role,key));
                assert(c.journal.canMap() && c.journal.attempted==last.closed && !c.out.duo);
            };
            reject(request^1,selector,1000,id);
            reject(request^(64ull<<32),selector,1000,id);
            if (round>1) {
                assert(last.duoReady() && last.previous && last.duoRegistry==id);
                reject(request-1,selector,1000,id);
                reject(uint32_t(request),selector,1000,id);
                reject(request,selector,1000,id+1);
                reject(request,selector,2000,id);
                reject(request,selector,1000,id,1);
                reject(request,PXIeRingDuo150,1000,id);
                reject(request,PXIeRingEight,1000,id);
                Journal broken=last;
                broken.previous=PXIeStreamWindowBytes+PXIeStreamGuard+64;
                assert(!broken.canMap());
                broken=last; broken.heldTag=1; assert(!broken.canMap());
                broken=last; broken.launchTag=1; assert(!broken.canMap());
            }
            // Exercise both allowed power-on counter behaviours. Export
            // the first full pair and a separate early close of pass two.
            const auto path=std::string(folder)+"/pass"+std::to_string(round)+(board?"B.bin":"A.bin");
            FILE *file=round==1 ? fopen(path.c_str(),"wbx"):nullptr;
            assert((round==1)==bool(file));
            c.run(board,duoGood,0,file,1000,20,0,selector);
            if (file) assert(!fclose(file));
            assert(c.journal.closed==round && c.journal.duoReady()==(round<PXIeDuoRepeatLimit));
            if (round==2) {
                Board stopped;
                stopped.journal=last;
                FILE *partial=fopen(path.c_str(),"wbx");
                assert(partial);
                stopped.run(board,duoGood,4,partial,1000,20,0,selector);
                assert(!fclose(partial) && !stopped.journal.canMap() && !stopped.journal.duoSeries);
            }
            last=c.journal;
        }
        Board fifth;
        assert(!last.canMap() && !last.begin(fifth.out,0x721+board,selector,
              Journal::sequence(source,5)|(uint64_t(last.previous)<<32),source,true,0,0,1000));
    }
    puts("Independent 20 s: 4 full passes on each card, stale, modified, truncated and fifth arm refused");
}

int main(int argc,char **argv) {
    if (argc==3 && std::string(argv[1])=="--series") {
        series(argv[2]);
        return 0;
    }
    if (argc==2 && std::string(argv[1])=="--turns") {
        turns();
        return 0;
    }
    if (argc==3 && std::string(argv[1])=="--turn-durations") {
        duration<1000,true>(argv[2],45,PXIeRingDuoFortyFive);
        duration<1000,true,true>(argv[2],180,PXIeRingDuo180);
        duration<5000,true,true>(argv[2],900,PXIeRingDuo900);
        puts("Duo circular recording: 45, 180 and 900 s, both writers complete, missing and withdrawn tickets checked");
        return 0;
    }
    if (argc==3 && std::string(argv[1])=="--stop-turn") {
        duration<1000,true>(argv[2],45,PXIeRingDuoFortyFive,true,PXIeFlowTail+4);
        return 0;
    }
    if (argc==3 && std::string(argv[1])=="--turn-180") {
        duration<1000,true,true>(argv[2],180,PXIeRingDuo180,true);
        return 0;
    }
    if (argc==3 && std::string(argv[1])=="--turn-900") {
        duration<5000,true,true>(argv[2],900,PXIeRingDuo900,true);
        return 0;
    }
    if (argc==3 && std::string(argv[1])=="--full-turn") {
        duration<1000,true>(argv[2],45,PXIeRingDuoFortyFive,true);
        return 0;
    }
    if (argc==3 && std::string(argv[1])=="--full-6250") {
        duration<5000>(argv[2],20,PXIeRingDuoTwenty,true);
        duration<5000>(argv[2],150,PXIeRingDuo150,true);
        return 0;
    }
    if (argc==3 && std::string(argv[1])=="--full-1250") {
        duration<1000>(argv[2],4,PXIeRingDuoFour,true);
        duration<1000>(argv[2],10,PXIeRingDuoTen,true);
        duration<1000>(argv[2],30,PXIeRingDuoThirty,true);
        return 0;
    }
    if (argc==3 && std::string(argv[1])=="--full-duo") {
        duration<10000>(argv[2],300,PXIeRingDuo300,true);
        return 0;
    }
    if (argc==3 && std::string(argv[1])=="--durations") {
        duration<1000>(argv[2],4,PXIeRingDuoFour);
        duration<1000>(argv[2],10,PXIeRingDuoTen);
        duration<1000>(argv[2],30,PXIeRingDuoThirty);
        duration<4000>(argv[2],16,PXIeRingDuoSixteen);
        duration<10000>(argv[2],40,PXIeRingDuoForty);
        duration<2000>(argv[2],60,PXIeRingDuoSixty);
        duration<4000>(argv[2],120,PXIeRingDuo120);
        duration<10000>(argv[2],300,PXIeRingDuo300);
        duration<5000>(argv[2],20,PXIeRingDuoTwenty);
        duration<5000>(argv[2],150,PXIeRingDuo150);
        puts("Extended duo: ten durations, both boards, 91676 complete windows, 80 stopped windows and 20 aborted turns");
        return 0;
    }
    assert(argc==1 || argc==3 || argc==5 || argc==9 || argc==13);
    static_assert(sizeof(PXIeRingHeader)==424 && offsetof(PXIeRingHeader,duo)==416);
    for (unsigned i=0;i<2;++i) {
        FILE *file=argc>=3 ? fopen(argv[i+1],"wbx") : nullptr;
        assert(argc==1 || file);
        Card().run(i,duoGood,0,file);
        if (file) assert(fclose(file)==0);
        if (argc>=5) {
            FILE *early=fopen(argv[i+3],"wbx");
            assert(early);
            Card().run(i,duoGood,4,early);
            assert(fclose(early)==0);
        }
        for (unsigned j=0;j<2;++j) {
            FILE *pair=argc>=9 ? fopen(argv[5+i+2*j],"wbx"):nullptr;
            assert(argc<9 || pair);
            Card().run(i,duoGood,j?4:0,pair,10000,i ? 300:175);
            if (pair) assert(!fclose(pair));
            FILE *loaded=argc==13 ? fopen(argv[9+i+2*j],"wbx"):nullptr;
            assert(argc!=13 || loaded);
            const unsigned mv=i?2000:1000,band=i?300:175;
            const auto preset=pxieTomicLivePreset(mv,band);
            const auto key=i ? pxieTomicManualKey(preset,3,-4,2,2):pxieTomicManualKey(preset,-2,1,1,1);
            assert(key);
            Card().run(i,duoGood,j?4:0,loaded,mv,band,key>>16);
            if (loaded) assert(!fclose(loaded));
        }
    }
    unsigned cases=0;
    for (unsigned mv:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u})
        for (unsigned band:{20u,175u,300u}) for(unsigned ac=0;ac<=3;++ac) for(unsigned term=0;term<=3;++term) {
            if (term && mv>5000) continue;
            auto key=pxieTomicManualKey(pxieTomicLivePreset(mv,band),
                mv==5000 && (term&1) ? 0:-4,mv==5000 && (term&2) ? 0:4,ac,term);
            assert(key);
            Card().run(cases++&1,duoGood,4,nullptr,mv,band,key>>16);
        }
    assert(cases==372);
    for (unsigned n:{1u,63u,64u,65u,1041u}) Card().run(0,duoGood,n);
    for (auto f:{duoStale,duoForward,duoFutureAck,duoStopZero,duoMissing,duoWithdraw,duoAbortGrant,duoChanged,duoOverlap})
    {
        Card().run(0,f);
        Card().run(0,f,0,nullptr,10000,20);
        Card().run(1,f,0,nullptr,2000,300,pxieTomicManualKey(pxieTomicLivePreset(2000,300),3,-4,3,3)>>16);
    }
    assert(!PXIeDuoRelease(nullptr,nullptr,1,1,1250,PXIeRingFourCount));
    assert(!PXIeDuoRelease(nullptr,nullptr,0,UINT32_MAX,1250,PXIeRingFourCount));
    puts("Two independent writers: 6252 full windows, 372 calibrated paths, stop, 27 ticket, DMA and seam failures passed");
}
