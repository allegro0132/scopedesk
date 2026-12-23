#include "stream_preset_bus.hpp"
#include <string>
static unsigned trials=0;
static FILE *liveProof=nullptr;
template<unsigned periodNS=1000> static unsigned exercise(unsigned method,unsigned mv,unsigned band,
                    unsigned issue=0,unsigned failAt=0,unsigned limit=2,Journal *previous=nullptr,FILE *file=nullptr,int first=0,int second=0,unsigned ac=0,unsigned term=0,
                    unsigned mv1=0,unsigned band1=0,unsigned badRead=0,unsigned bits=0,unsigned pulse=0) {
    ++trials;
    auto cal=withBands(tableFixture());
    if (term) cal=terminatedBands(cal);
    auto sweep=frontCheck(cal,mv,band,mv1,band1);
    auto hw=std::make_unique<PresetBus>();
    auto &c=*hw;
    c.ringMode=true;
    c.pulse=pulse;
    if (pulse) {c.probeMv=mv; c.probeBand=band;}
    c.streamPeriodNS=periodNS;
    c.clockPair=PXIeClockRounds(method)!=0 || periodNS==400 || periodNS==2000 ||
                periodNS==4000 || periodNS==10000;
    c.issue=issue;
    c.badRead=badRead;
    c.xorBits=bits;
    c.failAt=failAt;
    c.serial.loadMask=term;
    c.serial.spanMV=mv;
    c.serial.bandMHz=band;
    c.serial.span1MV=mv1;
    c.serial.band1MHz=band1;
    auto state=std::make_unique<Series<true,periodNS>>();
    auto &s=*state;
    auto mem=std::make_unique<uint64_t[]>(PXIeRingBytes/8);
    auto h=reinterpret_cast<PXIeRingHeader*>(mem.get());
    PXIeRingControl ack{};
    Producer out{h,&ack};
    const unsigned origin=PXIeRingAfterFront;
    const unsigned n=PXIeRingLimit(method);
    assert(periodNS==PXIeRingPeriodNS(method));
    Journal own{};
    auto &book=previous?*previous:own;
    const auto key=pxieTomicRingKey(sweep.profile.key(),first,second,ac,term);
    assert(key);
    PXIeTomicPosition pos{};
    if (sweep.profile.split()) {
        assert(!pxieTomicManualPosition(key,PXIeStampAPI,&pos));
        assert(!pxieTomicRingPosition(key,PXIeSplitRingAPI-1,&pos));
        assert(!pxieTomicListenerSetting(key,PXIeJointSweepAPI-1,&pos));
        assert(!!pxieTomicListenerSetting(key,PXIeStampAPI,&pos)==!!(key>>16));
        if (key>>16) assert(pos.preset==(key&0xffff) && pos.loadMask==(key>>26));
        assert(!pxieTomicRingPosition(key|(1ull<<28),PXIeStampAPI,&pos));
    }
    assert(pxieTomicRingPosition(key,PXIeStampAPI,&pos) && pos.first==first && pos.second==second &&
           pos.preset==sweep.profile.key() && pos.acMask==ac && pos.loadMask==term);
    const uint32_t tag=key>>16;
    assert(pxieTomicStreamTagValid(tag,PXIeStampAPI));
    assert(!!pxieTomicStreamTagValid(tag,PXIeStreamLoadAPI-1)==!term);
    assert(!pxieTomicStreamTagValid(tag|0x1000,PXIeStampAPI));
    const auto request=Journal::sequence(origin,1+book.closed)|(tag<<16);
    const auto original=sweep.profile;
    assert(!book.begin(out,456,method,request^(1ull<<32),origin,true,tag));
    if (tag) {
        assert(!book.begin(out,456,method,request,origin,true));
        assert(!pxieTomicDuoTagValid(tag,PXIeDuoPositionAPI-1));
        assert(pxieTomicDuoTagValid(tag,PXIeStampAPI));
        assert(!book.begin(out,456,PXIeRingDuoEight,request,origin,true,tag^1u));
        assert(!book.begin(out,456,method,(tag<<16)|1,0,false,tag));
    }
    assert(!book.begin(out,456,method,request,origin));
    assert(!book.begin(out,456,method,request+1,origin,true));
    assert(!book.begin(out,456,method,1,0,true));
    assert(!book.begin(out,456,PXIeRingDuoEight,request,origin,false));
    if (book.closed) assert(!book.begin(out,456,PXIeRingDuoEight,request,origin,true));
    if (PXIeClockRounds(method)) {
        assert(!book.begin(out,456,method,1));
        for (unsigned other=PXIeRingClockFive;other<=PXIeRingClockFifteen;++other) {
            if (method!=other && (book.closed || (other!=PXIeRingClockSix && other!=PXIeRingClockFive)))
                assert(!book.begin(out,456,other,request,origin,true,tag));
        }
        unsigned wrong=tag==0 ? 141:0;
        assert(!book.begin(out,456,method,Journal::sequence(origin,book.closed+1)|(wrong<<16),origin,true,wrong));
        if (book.closed) assert(!book.begin(out,456,PXIeRingOne,request,origin,true,tag));
    }
    assert(book.begin(out,456,method,request,origin,true,tag));
    s.producer=&out;
    s.requested=n;
    s.previousStop=book.previous;
    c.initialBytes=book.previous;
    s.priorRecordings=book.closed;
    s.finiteSource=issue==8?0:origin;
    Front<PresetBus,PresetBus> front(&c,7,c,&c.available);
    assert(!front.resolve(nullptr,&sweep) && !front.resolve(&cal,nullptr));
    for (uint64_t bad:{1ull,127ull,168ull,209ull,0x10080ull,1ull<<48,~0ull}) {
        assert(!front.resolve(&cal,&sweep,bad) && !front.ready() && !front.tag);
    }
    if (mv>5000) assert(!front.resolve(&cal,&sweep,0xc00));
    if (mv==5000) assert(!front.resolve(&cal,&sweep,0xc80));
    if (mv1>5000) assert(!front.resolve(&cal,&sweep,0x800));
    if (mv1==5000) assert(!front.resolve(&cal,&sweep,0x880));
    assert(front.resolve(&cal,&sweep,tag) && !front.resolve(&cal,&sweep));
    assert(front.tag==tag && front.key()==key && sweep.profile.sameInputs(original));
    front.probeRequested=pulse!=0;
    if (pulse) {
        front.probe.passive=mv==10000;
        assert(!front.canProbe());
        front.probe.passive=mv==1000;
    }
    assert(front.canProbe()==(pulse!=0));
    for (unsigned k=0;k<2;++k) {
        const auto pos=k?second:first;
        const auto span=k && mv1 ? mv1:mv;
        const auto filter=k && band1 ? band1:band;
        const bool loaded=(term>>k)&1;
        const auto f=pxieTomicFront(cal.image,sizeof cal.image,k,loaded?50:1000000,loaded?((ac>>k)&1):0,
                     filter==300 ? 0:filter,span,(double(span)/1000.)*pos/32,1,0);
        assert(f.status==PXIeTomicOK && f.offsetDAC==front.profile.bias[k][analog::center]);
        assert(f.bandMHz==(loaded && filter==300 ? 500:filter));
        const unsigned cap=loaded?pxieTomicU32(cal.image,700+k*12):sweep.profile.cap[k];
        assert(front.profile.cap[k]==cap);
    }
    Run run(&c,7,c,s,&c.available);
    if (issue!=9) run.front=&front;
    PXIeRingLiveClock live{};
    assert(!PXIeReadLiveClock(h,456,method,&live));
    auto take=[&](unsigned i) {
        auto f=PXIeRingRead(h,&ack,456,n,i);
        assert(f && f->progress[0]==pair(i,i*step));
        bool expected=PXIeFrontClockMethod(method);
        assert(bool(PXIeReadLiveClock(h,456,method,&live))==expected);
        if (expected) {
            assert(live.round==s.priorRecordings+1 && live.frontKey==key && live.limit==n &&
                   live.registry==456 && live.method==method && live.steps==15 &&
                   live.ratio==(0x02000000|PXIeRingDivisor(method)) && live.normalADC==1 &&
                   live.centers==(front.profile.bias[0][analog::center] |
                                  (uint32_t(front.profile.bias[1][analog::center])<<16)));
            assert(!PXIeReadLiveClock(h,457,method,&live) && !PXIeReadLiveClock(h,456,PXIeRingStepForty,&live));
            if (!i) {
                auto *v=reinterpret_cast<PXIeRingLiveClock*>(reinterpret_cast<uint8_t*>(h)+PXIeRingLiveClockOffset);
                auto alter=[&](auto &field,auto value) {
                    const auto keep=field;
                    field=value;
                    PXIeRingLiveClock invalid{};
                    assert(!PXIeReadLiveClock(h,456,method,&invalid));
                    field=keep;
                };
                alter(v->api,0);alter(v->registry,1);alter(v->method,0);alter(v->limit,10);
                alter(v->divisor,0);alter(v->round,0);alter(v->round,17);alter(v->frontKey,0);
                alter(v->source,0);alter(v->steps,7);alter(v->steps,31);alter(v->ratio,v->divisor);alter(v->normalADC,0);
                alter(h->duo,1);alter(h->published,0);alter(h->published,n+1);alter(h->state,PXIeRingRejected);
                assert(PXIeReadLiveClock(h,456,method,&live));
            }
        }
        if (file && liveProof && !i) assert(std::fwrite(&live,sizeof live,1,liveProof)==1);
        if (file) assert(std::fwrite(f,sizeof(*f),1,file)==1);
        assert(PXIeRingAcknowledge(&ack,i));
    };
    auto read=[&](RingWave &w) {
        assert(!c.driving && !c.route);
        const auto i=c.reads++;
        assert(!c.cmd && c.arm && c.seenAtArm==c.activity && c.activity==front.atArm);
        for (unsigned k=0;k<2;++k) {
            assert(c.serial.codes[k]==front.profile.bias[k][analog::center]);
            assert(c.serial.cap[k]==front.profile.cap[k]);
        }
        if (i) take(i-1);
        Window d;
        d.initial=d.payloadBytes=PXIeStreamWindowBytes;
        d.stride=PXIeRingStride;
        d.seek=i*step;
        if (issue==7 && i==1) d.fault=1;
        Test tx(&d,7,d,d,w.bus,&w);
        tx.run(true);
        assert(!d.cmd && d.grants<=1);
        if (i+1==limit) PXIeRingStop(&ack);
        c.time+=850;
    };
    run.run(true,read);
    if (pulse) {
        const auto &proof=front.probe;
        if (!proof.ok()) std::fprintf(stderr,"PFI error %u stage %u writes %u reads %u status %x entered %u\n",
            unsigned(s.control.error),proof.stage,proof.writes,proof.reads,s.control.status,s.entered);
        assert(proof.ok() && proof.echo==(pulse==1 ? 0x130u:0u) && c.probeWrites==5);
        assert(proof.startedUS>=s.points[63].after && proof.stoppedUS<=s.points[64].before);
        assert(!c.driving && !c.route);
    } else assert(!front.probe.stage && !c.probeWrites);
    uint64_t summary[16]{};
    s.seal(summary);
    if (badRead) {
        if (s.accepted || c.statusReads<badRead)
            std::fprintf(stderr,"read %u/%u term=%u first=0x%x last=0x%x active=0x%x writes=%u frames=%u\n",
                         c.statusReads,badRead,term,front.readyStatus,front.releasedStatus,s.control.status,c.writes,c.reads);
        assert(!s.accepted && c.statusReads>=badRead);
        if (badRead==1) assert(!c.armed && !c.reads);
        if (badRead<=3) assert(!c.reads);
        if (badRead==6) assert(!front.returned);
    }
    if (s.accepted!=(issue==0 && !failAt && !badRead)) {
        std::fprintf(stderr,"unexpected preset %u/%u issue %u failAt %u accepted %u error %u flags %x front %u/%u at %x serial %u/%u setup %u release %u checks %u\n",
            mv,band,issue,failAt,s.accepted,unsigned(s.control.error),s.control.flags,front.phase,
            unsigned(front.r.error),front.r.errorAt,front.serial.commands,front.serial.writes,
            front.setupUS,front.releaseUS,front.checks);
        std::abort();
    }
    assert(!c.cmd && !c.afterLost && !c.pulses && c.armed<=1);
    if (s.accepted) {
        if (c.clockPair) {
            const unsigned div=periodNS*5/4;
            assert(c.clockWrites==2 && s.control.clockSteps==31 && s.control.ratio==(0x02000000u|div));
            assert(h->trace[11]==pair(31,0x02000000u|div));
            assert(h->trace[12]==pair(0xe801e848u,0x6801e848u));
            assert(h->trace[13]==pair(0x32000000u|div,0x0a000000u|div));
            s.control.clockSteps^=16;
            assert(!s.valid());
            s.control.clockSteps^=16;
        } else assert(!c.clockWrites && !s.control.clockSteps);
        if (term) {
            const unsigned a=(ac&1?0:2)+(mv>=2000 && (term&1)?1:0);
            const unsigned b=(ac&2?0:8)+((mv1?mv1:mv)>=2000 && (term&2)?4:0);
            std::vector<uint32_t> expected{a};
            if (term&1) expected.push_back(a);
            expected.push_back(a|b);
            if (term&2) expected.push_back(a|b);
            if (term&1) expected.push_back(a|b);
            expected.push_back(b);
            if (term&2) expected.push_back(b);
            expected.push_back(0);
            assert(front.termination()==(0x0c030c03u^term));
            assert(c.statusReads==s.completed+4);
            assert(c.serial.relayStates==expected && !c.serial.latch);
            assert(!front.serial.applied && !sweep.profile.loadMask && front.profile.loadMask==term);
            assert(sweep.profile.sameInputs(original));
        } else c.serial.checkHighZ(ac);
        assert((front.armEvidence()>>16)==pxieTomicSweepProof(sweep.profile.key(),PXIeStampAPI,ac,term));
        if (ac || term) {
            front.serial.latchLog^=1;
            assert(!front.ok());
            front.serial.latchLog^=1;
        }
        assert(front.profile.acMask==ac && !sweep.profile.acMask);
        assert(front.serial.commands!=20 || front.r.readyPolls==276);
        assert(!c.arm && s.valid() && front.ok() && c.activity==front.serial.writes && c.observations==3);
        assert(s.completed==(limit?limit:n) && out.next==s.completed && h->summary[10]==pair(request-1,s.previousStop));
        assert(!book.receipt(out,456,request));
        take(s.completed-1);
        assert(book.receipt(out,456,request) && !book.receipt(out,456,book.attempted));
        assert(!book.receipt(out,456,request^(1u<<16)));
        if (c.clockPair) {
            for (auto *word : {h->control+12,h->trace+11,h->trace+12,h->trace+13}) {
                const unsigned firstBit=word==h->control+12 ? 32u:0u;
                for (unsigned i=firstBit;i<64;++i) {
                    *word^=1ull<<i;
                    assert(!book.receipt(out,456,request));
                    *word^=1ull<<i;
                }
            }
            const unsigned limit=h->limit;
            h->limit=limit==PXIeRingClockCount ? PXIeClockSixCount:PXIeRingClockCount;
            assert(!book.receipt(out,456,request));
            h->limit=limit;
        }
        h->summary[10]^=1u<<16;
        assert(!book.receipt(out,456,request));
        h->summary[10]^=1u<<16;
        assert(book.receipt(out,456,request));
        book.finish(out);
        assert(!book.accepts(0) && book.source==origin);
        if (file) {
            const uint64_t values[]={front.key(),front.profile.bias[0][analog::center],
                front.profile.bias[1][analog::center],front.profile.cap[0],front.profile.cap[1],
                front.serial.commands,front.serial.writes,front.armEvidence(),front.r.readyPolls,
                front.serial.spent,front.setupUS,front.releaseUS,front.checks,front.termination()};
            assert(std::fwrite(h,sizeof(*h),1,file)==1 && std::fwrite(values,sizeof values,1,file)==1);
        }
    } else {
        assert(PXIeRingState(h)==PXIeRingRejected && !book.ready() && !book.receipt(out,456,request));
        if (issue==8 || issue==9) assert(!c.io && !c.writes && !c.armed);
        if (issue==7) assert(front.ok() && !c.arm);
        if (issue==10) assert(!c.armed && !c.reads && c.clockWrites==2 && s.control.clockSteps==23 &&
            s.control.error==rec::Error::decimation);
        if (issue==11) assert(!c.writes && !c.armed && !c.clockWrites);
    }
    const unsigned before=c.total+c.writes+c.activity;
    run.run(true,read);
    if (front.r.attempted) assert(!front.apply());
    assert(before==c.total+c.writes+c.activity);
    return c.total;
}

template<unsigned ns> static void clockRate(Journal &book,unsigned selector,FILE *file,bool complete) {
    const unsigned length=PXIeRingLimit(selector);
    const unsigned start=book.closed;
    assert(PXIeClockSelectorForLimit(length)==selector && PXIeRingPeriodNS(selector)==ns);
    assert(PXIeClockRounds(selector)==12 && start%4==0);
    for (unsigned point=1;point<=4;++point) {
        auto before=book;
        assert(before.ready() && PXIeClockPointIndex(selector,start+point)==point);
        const int first=point==2 ? -3:0,second=point==3 ? 3:0;
        for (unsigned bad:{7u,8u,9u,10u,11u}) {
            auto scratch=before;
            exercise<ns>(selector,bad==11?1000:10000,20,bad,0,2,&scratch,nullptr,first,second);
            assert(!scratch.ready());
        }
        exercise<ns>(selector,10000,20,0,0,complete?0:2,&book,file,first,second);
        assert(book.clockSelector==selector && book.closed==start+point && book.attempted==book.closed);
        assert(book.ready()==(book.closed<12));
    }
}
static void clockSweep(FILE *file,bool complete=true) {
    Journal book;
    clockRate<2000>(book,PXIeRingClockSix,file,complete);
    clockRate<4000>(book,PXIeRingClockNine,file,complete);
    clockRate<10000>(book,PXIeRingClockFifteen,file,complete);
    unsigned n=0;
    for (unsigned ordinal=0;ordinal<=17;++ordinal) {
        for (unsigned s=PXIeRingFour;s<=PXIeRingLast;++s) {
            const unsigned expected=ordinal>=1 && ordinal<=12 &&
                (ordinal<=4 ? (s==PXIeRingClockSix || s==PXIeRingClockFive):
                ordinal<=8 ? s==PXIeRingClockNine:s==PXIeRingClockFifteen) ? 1+(ordinal-1)%4:0;
            assert(PXIeClockPointIndex(s,ordinal)==expected);
            const unsigned tag=expected==2 ? 141:expected==3 ? 171:0;
            for (unsigned pos=0;pos<0x1000;++pos) {
                assert(!!PXIeClockRequest(s,ordinal,(uint64_t(pos)<<16)|10000u)==(expected && pos==tag));
                ++n;
            }
        }
    }
    std::printf("Slow clock sweep: twelve ordered points, three rates, %u tag and selector checks\n",n);
}

template<unsigned ns> static void normalRate(Journal &book,unsigned selector,FILE *file,bool complete) {
    const unsigned start=book.closed;
    const bool switched=ns!=1000;
    assert(PXIeRingPeriodNS(selector)==ns && !PXIeClockRounds(selector));
    assert(bool(PXIeFrontClockMethod(selector))==switched && start<12);
    for (unsigned bad:{7u,8u,9u,10u}) {
        if (bad==10 && !switched) continue;
        auto scratch=book;
        exercise<ns>(selector,1000,300,bad,0,2,&scratch,nullptr,-2,1,1,1);
        assert(!scratch.ready());
    }
    exercise<ns>(selector,1000,300,0,0,complete ? 0:2,&book,file,-2,1,1,1);
    assert(book.frontClock==(switched ? selector:0) && !book.clockSelector);
    assert(book.closed==start+1 && book.attempted==book.closed && book.ready());
}

static void normalClocks(FILE *file) {
    Journal book;
    const bool complete=!file;
    normalRate<400>(book,PXIeRingOne,file,complete);
    normalRate<1000>(book,PXIeRingFour,file,complete);
    normalRate<400>(book,PXIeRingTwo,file,complete);
    normalRate<400>(book,PXIeRingTwelve,file,complete);
    normalRate<2000>(book,PXIeRingEight,file,complete);
    normalRate<2000>(book,PXIeRingSixty,file,complete);
    normalRate<1000>(book,PXIeRingFour,file,complete);
    normalRate<4000>(book,PXIeRingSixteen,file,complete);
    normalRate<4000>(book,PXIeRing120,file,complete);
    normalRate<10000>(book,PXIeRingForty,file,complete);
    normalRate<10000>(book,PXIeRing300,file,complete);
    normalRate<1000>(book,PXIeRingFour,file,complete);
    // Independent expected D and DMA window count, including rollover witnesses.
    constexpr struct { unsigned method, divisor, limit; } fast[]={
        {PXIeRingLarge250,40,518}, {PXIeRingLarge333,30,691},
        {PXIeRingLarge400,25,829}, {PXIeRingLarge500,20,1039},
        {PXIeRingEight200,50,108}, {PXIeRingEight400,25,219},
        {PXIeRingEight500,20,276}, {PXIeRingEight667,15,91}
    };
    unsigned checks=0,matched=0;
    for (unsigned s=PXIeRingFour;s<=PXIeRingLast;++s) {
        bool pair=s==PXIeRingBulk80 || s==PXIeRingBulk100 || s==PXIeRingBulk125 || s==PXIeRingBulk200 ||
            s==PXIeRingTurn80 || s==PXIeRingTurn100 || s==PXIeRingTurn125 || s==PXIeRingTurn200 ||
            s==PXIeRingDoubleOne || s==PXIeRingOne || s==PXIeRingTwo || s==PXIeRingTwelve || s==PXIeRingEight ||
            s==PXIeRingSixty || s==PXIeRingSixteen || s==PXIeRing120 || s==PXIeRingForty || s==PXIeRing300;
        for (const auto &p:fast) if (p.method==s) {
            assert(!pair && PXIeRingDivisor(s)==p.divisor && PXIeRingLimit(s)==p.limit);
            assert(PXIeBulkForLimit(p.limit)==s && !PXIeFrontClockShape(p.divisor+1,p.limit));
            pair=true;
            ++matched;
        }
        assert(bool(PXIeFrontClockMethod(s))==pair);
        ++checks;
    }
    assert(matched==8 && !PXIeFrontClockMethod(0) && !PXIeFrontClockMethod(PXIeRingLast+1));
    std::printf("Normal clocks: 9 paired profiles, 3 returns, 45 fault stops, %u selectors, %s\n",
                checks,complete ? "complete":"early");
}

int main(int argc,char **argv) {
    if (argc==2 && std::string(argv[1])=="--pfi1") {
        Journal book{};
        for (unsigned pulse:{0u,1u,2u,0u}) {
            exercise<400>(PXIeRingOne,10000,20,0,0,0,&book,nullptr,0,0,0,0,0,0,0,0,pulse);
        }
        assert(book.closed==4);
        std::puts("PFI 1, 10 Vpp DC high Z: two gated and two silent records, 2608 DMA windows");
        for (unsigned band:{20u,300u}) {
            Journal ten{};
            for (unsigned pulse:{0u,2u,1u,0u})
                exercise<400>(PXIeRingOne,1000,band,0,0,0,&ten,nullptr,0,0,0,0,0,0,0,0,pulse);
            assert(ten.closed==4);
        }
        std::puts("P6139B, 1 Vpp high Z at 20 MHz and 300 MHz: 5216 DMA windows");
        return 0;
    }
    if (argc==3 && std::string(argv[1])=="--front-clock") {
        FILE *file=std::fopen(argv[2],"wbx");
        assert(file);
        liveProof=std::fopen((std::string(argv[2])+".preview").c_str(),"wbx");
        assert(liveProof);
        normalClocks(file);
        assert(!std::fclose(file) && !std::fclose(liveProof));
        liveProof=nullptr;
        normalClocks(nullptr);
        return 0;
    }
    const bool full=argc==3 && std::string(argv[1])=="--clock-sweep-full";
    if (full || (argc==3 && std::string(argv[1])=="--clock-sweep")) {
        FILE *file=std::fopen(argv[2],"wbx");
        assert(file);
        clockSweep(file,full);
        assert(!std::fclose(file));
        return 0;
    }
    clockSweep(nullptr);
    assert(argc<=2);
    const char *name=argc==2?argv[1]:nullptr;
    FILE *file=name ? std::fopen(name,"wbx"):nullptr;
    assert(!name || file);
    unsigned faults=0;
    for (unsigned term:{1u,2u,3u}) for (unsigned n=1;n<=6;++n) {
        for (unsigned bits:{1u,2u,3u,0x100u,0x400u,0x800u,0x10000u}) {
            exercise(PXIeRingFour,1000,20,0,0,2,nullptr,nullptr,0,0,3,term,0,0,n,bits);
            ++faults;
        }
    }
    assert(faults==126);
    std::puts("Ring loads: 126 faults during entry, first sample, two windows, final sample and release rejected");
    auto reads=exercise(PXIeRingFour,10000,20,0,0,2,nullptr,file);
    exercise<4000>(PXIeRingSixteen,1000,300,0,0,2,nullptr,file);
    auto shifted=exercise(PXIeRingFour,10000,20,0,0,2,nullptr,file,-4,3);
    exercise<4000>(PXIeRingSixteen,1000,300,0,0,2,nullptr,file,2,-1);
    exercise(PXIeRingFour,10000,20,0,0,2,nullptr,file,-4,3,1);
    exercise<4000>(PXIeRingSixteen,1000,300,0,0,2,nullptr,file,2,-1,2);
    exercise(PXIeRingFour,10000,20,0,0,2,nullptr,file,0,0,3);
    exercise<4000>(PXIeRingSixteen,1000,300,0,0,2,nullptr,file,2,-1,1,1);
    exercise(PXIeRingFour,50,20,0,0,2,nullptr,file,-4,3,3,2);
    auto loaded=exercise<4000>(PXIeRingSixteen,5000,300,0,0,2,nullptr,file,0,0,0,3);
    exercise(PXIeRingFour,50000,20,0,0,2,nullptr,file,-3,4,1,2,2000,300);
    auto split=exercise<4000>(PXIeRingSixteen,50,300,0,0,2,nullptr,file,2,0,2,3,5000,175);
    exercise<400>(PXIeRingClockFive,10000,20,0,0,2,nullptr,file);
    if (file) assert(!std::fclose(file));
    for (unsigned i=1;i<=split;++i)
        exercise<4000>(PXIeRingSixteen,50,300,0,i,2,nullptr,nullptr,2,0,2,3,5000,175);
    unsigned mixed=0,invalid=0;
    for (unsigned a=0;a<30;++a) for (unsigned b=0;b<30;++b) if (a!=b) {
        const auto key=pxieTomicSweepKey(pxieTomicPresetAt(a),pxieTomicPresetAt(b),PXIeStampAPI);
        const unsigned mv[]={50,100,200,500,1000,2000,5000,10000,20000,50000},band[]={20,175,300};
        for (unsigned ac=0;ac<4;++ac) for (unsigned term=0;term<4;++term) {
            for (int i=-4;i<=4;++i) for (int j=-4;j<=4;++j) {
                const bool legal=(!(term&1) || a%10<6 || (a%10==6 && !i)) &&
                                 (!(term&2) || b%10<6 || (b%10==6 && !j));
                assert(bool(pxieTomicRingKey(key,i,j,ac,term))==legal);
                invalid+=!legal;
            }
            if (((term&1) && a%10>6) || ((term&2) && b%10>6)) continue;
            ++mixed;
            const int i=a%10==6 ? 0:int(b%9)-4,j=b%10==6 ? 0:int(a%9)-4;
            exercise(PXIeRingFour,mv[a%10],band[a/10],0,0,2,nullptr,nullptr,i,j,ac,term,mv[b%10],band[b/10]);
        }
    }
    std::printf("Mixed stream: %u records, %u invalid settings, %u interrupted reads\n",mixed,invalid,split);
    for (auto mv:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u})
        for (auto band:{20u,175u,300u})
            for (int a=-4;a<=4;++a) for (int b=-4;b<=4;++b)
                for (unsigned ac=0;ac<4;++ac)
                    exercise(PXIeRingFour,mv,band,0,0,2,nullptr,nullptr,a,b,ac);
    unsigned count=0;
    for (auto mv:{50u,100u,200u,500u,1000u,2000u,5000u})
        for (auto band:{20u,175u,300u})
            for (int a=-4;a<=4;++a) for (int b=-4;b<=4;++b)
                for (unsigned ac=0;ac<4;++ac) for (unsigned term=1;term<=3;++term) {
                    if (mv==5000 && ((a && (term&1)) || (b && (term&2)))) continue;
                    ++count;
                    exercise(PXIeRingFour,mv,band,0,0,2,nullptr,nullptr,a,b,ac,term);
                }
    assert(count==17724);
    for (unsigned i=1;i<=loaded;++i)
        exercise<4000>(PXIeRingSixteen,5000,300,0,i,2,nullptr,nullptr,0,0,0,3);
    for (unsigned i=1;i<=9;++i) exercise(PXIeRingFour,1000,175,i,0,2,nullptr,nullptr,2,0,2,1);
    for (unsigned i=1;i<=shifted;++i) {
        exercise(PXIeRingFour,10000,20,0,i,2,nullptr,nullptr,-4,3);
        exercise(PXIeRingFour,10000,20,0,i,2,nullptr,nullptr,-4,3,1+(i%3));
    }
    for (unsigned i=1;i<=9;++i) exercise(PXIeRingFour,10000,20,i);
    for (unsigned i=1;i<=reads;++i) exercise(PXIeRingFour,10000,20,0,i);
    Journal timing;
    exercise<400>(PXIeRingClockFive,10000,20,0,0,0,&timing);
    exercise<400>(PXIeRingClockFive,10000,20,0,0,5,&timing,nullptr,-3,0);
    exercise<400>(PXIeRingClockFive,10000,20,0,0,3,&timing,nullptr,0,3);
    exercise<400>(PXIeRingClockFive,10000,20,0,0,2,&timing);
    assert(timing.closed==4 && !timing.ready());
    for (unsigned k:{7u,8u,9u,10u}) exercise<400>(PXIeRingClockFive,10000,20,k);
    exercise<400>(PXIeRingClockFive,1000,20,11);
    exercise<400>(PXIeRingClockFive,10000,175,11);
    Journal previous;
    exercise(PXIeRingFour,10000,20,0,0,0,&previous);
    exercise<2000>(PXIeRingEight,10000,20,0,0,129,&previous,nullptr,1,-3);
    exercise<4000>(PXIeRingSixteen,10000,20,0,0,63,&previous);
    exercise<10000>(PXIeRingForty,10000,20,0,0,1,&previous,nullptr,-4,4);
    exercise<5000>(PXIeRingTwenty,1000,20,0,0,0,&previous,nullptr,-3,0);
    exercise<5000>(PXIeRing150,2000,175,0,0,71,&previous,nullptr,0,3,1,2);
    exercise<600>(PXIeRingThree,10000,20,0,0,0,&previous,nullptr,-3,0);
    exercise<600>(PXIeRingEighteen,1000,20,0,0,65,&previous,nullptr,0,3,1,2);
    for (unsigned tag:{1u,2u}) for (unsigned n=1;n<=6;++n)
        exercise<600>(PXIeRingThree,1000,20,0,0,2,nullptr,nullptr,0,0,0,tag,0,0,n,tag);
    exercise<400>(PXIeRingOne,20000,175,0,0,0,&previous,nullptr,3,-1);
    exercise<400>(PXIeRingTwo,50,20,0,0,190,&previous,nullptr,-1,1);
    exercise<400>(PXIeRingTwelve,50000,300,0,0,71,&previous);
    exercise<400>(PXIeRingOne,1000,300,0,0,0,&previous,nullptr,4,-4,3,2);
    exercise<2000>(PXIeRingEight,2000,175,0,0,5,&previous,nullptr,-1,1,0,3);
    exercise<10000>(PXIeRingForty,5000,20,0,0,3,&previous,nullptr,0,4,2,1);
    std::printf("Front-end ring: %u trials, 9720 high-Z and 17724 loaded settings, %u interrupted reads, seven dividers, stop and restoration passed\n",trials,reads+2*shifted+loaded);
}
