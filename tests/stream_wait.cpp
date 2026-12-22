#include "stream_bus.hpp"
#include "band_fixture.hpp"
#include "trim_bus.hpp"
#include "stream_preset_bus.hpp"
#include "sweep_bus.hpp"
#include <cstring>
#include <string>
using namespace topaz::stream;
#ifdef PXIE_WAIT_TWENTY
constexpr unsigned period=5000,method=PXIeRingWaitTwenty,otherMethod=PXIeRingWaitForty;
#else
constexpr unsigned period=10000,method=PXIeRingWaitForty,otherMethod=PXIeRingWaitTwenty;
#endif
constexpr unsigned rateFlag=period==5000 ? 0x10000000u:0;
constexpr unsigned limit=PXIeRingFourCount;
constexpr unsigned source=PXIeRingAfterFront;
constexpr unsigned timeout=PXIeRingWaitQuiet;
constexpr uint64_t serialID=456;
static unsigned passed=0,expired=0,failed=0;

struct WaitBus:InputBus {
    // Independent status observation. Never change the selector write.
    unsigned activeStart=0x46,releasedStart=0x3c076;
    unsigned at,fill,issue,chosen=0,checks=0,polled=0,reads=0,frozen=0;
    uint64_t startUS=0;
    WaitBus(unsigned key,unsigned at,unsigned fill,unsigned issue):
        InputBus(false),at(at),fill(fill),issue(issue) {
        PXIeSenseChoice x{};
        assert(pxieSenseChoice(key,1000,&x));
        channel=x.input;rising=x.rising;
        ringMode=true;streamPeriodNS=period;
    }
    void delayUS(unsigned us) {
        assert(cmd==2 && us>0 && us<=50000);
        time+=us;
        if (issue==10 && us==2000) --time;
        if (issue==11 && us==2000) time+=120000;
    }
    unsigned cursor() const {return startUS ? 64+unsigned((time-startUS)*8000/period&~63ull):0;}
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        InputBus::MemoryRead32(b,a,v);
        time+=3;
        if (gone || *v==UINT32_MAX) return;
        if (a==0x20a50) {
            *v=chosen==0?2:chosen==2?activeStart:releasedStart;
            if (issue>=51 && issue<=58) {
                constexpr unsigned init[]   ={0,0x4000,2,2,2,2,2,2};
                constexpr unsigned active[] ={0x47,0x47,0x45,0x48,0x47,0x47,0x47,0x47};
                constexpr unsigned final[]  ={0x3c076,0x3c076,0x3c076,0x3c076,0,2,0x4000,0x47};
                *v=(chosen==0?init:chosen==2?active:final)[issue-51];
            }
            if (!chosen && select==4 && !issue && activeStart==0x47) *v=0x3c076;
            if (issue>=59 && issue<=66 && !chosen) {
                constexpr unsigned cold[]  ={0,0x4000,2,2,0,0x4000,2,2};
                constexpr unsigned setup[] ={0x3c076,0x3c076,0x3c077,0x47,2,0,0,0x10148};
                *v=(select==4 ? setup:cold)[issue-59];
            }
            if (issue==1+chosen/2) *v=0x10230;
        }
        if (a==0x20a10 && issue==4 && arm) *v=0x120;
        if (a==0x20a30) {
            if (issue==5 && checks==4) *v=0x130;
            ++checks;
        }
        if (a==0x20a34 && issue==6 && armed && !arm) *v=1;
        if (a==0x201a0 && arm) {
            const bool running=at<timeout && polled>=at;
            if (running && !startUS) startUS=time;
            *v=!running?2:polled<at+fill?3:5;
            if (issue==7 && polled==2) *v=7;
            if (issue==8 && polled==3) *v=3;
            if (issue==9 && polled==2) *v=5;
            if (issue==12 && polled==21) *v=5;
            if (issue==13 && polled==at+fill+1) *v=2;
            if (issue==14 && polled==at+fill+1) *v=3;
            if (issue==15 && polled>=at) *v=3;
            if (issue==16 && polled==at+fill+3) *v=3;
            ++polled;
        }
        if (a==0x2109c && armed) {
            *v=arm ? cursor():frozen;
            if (issue==17 && polled==1) *v=64;
            if (issue==18 && polled==22) *v=64;
            if (issue==19 && !arm) *v=64;
            if (issue==20 && polled==at+fill+2) *v=64;
            if (issue==21 && polled==at+fill+2) *v|=2;
            if (issue==22 && polled==at+fill+4) *v=0;
            if (issue==23 && polled==at+fill+1) *v=seq::target(0);
        }
        if (a==0x210a4 && armed) {
            *v=(issue==24 && polled==2) || (issue==25 && polled==22) ||
               (issue==26 && !arm) || (issue==27 && polled==at+fill+2);
        }
        if (a==0x201f8 && issue==28 && polled==21) *v=0xc01;
        if (a==0x201f8 && issue==29 && polled==22) *v=0;
        if (a==0x201f8 && issue==30 && polled==at+fill+5) *v=0xc02;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(cmd==2 && !gone && a!=0x20a10 && a!=0x20a30 && a!=0x20a34 && a!=0x20b1c);
        if (arm) assert(a!=0x20e54 && a!=0x20e5c && a!=0x20e60);
        if (a==0x20a50 && select==4) {
            assert(!arm && (v==0x10000 || v==0x10148 || v==0x10048 || v==0x4000));
            ++chosen;
            reg(a)=v;
            return;
        }
        if (a==trig::rx && v==0x18000) {RecordBus::MemoryWrite32(b,a,v);return;}
        if (a==0x20184 && v==1) assert(sourceSet && !armed && chosen==2 && reg(0x20e00)==0x11df);
        const bool running=arm;
        InputBus::MemoryWrite32(b,a,v);
        if (running && !arm) frozen=cursor();
    }
};

// Compare complete arm-through-stop executions at the same base clock.
// The two bus models implement their own cursor and trigger state machines.
// Compare only data-path control registers. START, comparator and cursor
// polling traffic differ by construction and must not define this layout.
using Writes=std::vector<std::pair<unsigned,unsigned>>;
struct LayoutLog {
    Writes acquisition,dma;
    std::vector<uint64_t> samples;
    void control(unsigned address,unsigned value) {
        switch (address) {
        case 0x20e5c:
            if (value!=(0x810180|PXIeADCMode) && value!=(0x811180|PXIeADCMode)) return;
            break;
        case 0x20e54:
            if (value!=0x02021710) return;
            break;
        case 0x20134: case 0x20420: case 0x2042c: // clock
        case 0x20290: case 0x20298: case 0x202a0: // bounds
        case 0x21010: case 0x21014: case 0x2102c: case 0x2104c:
        case 0x21088: case 0x31000: case 0x31054: break;
        default: return;
        }
        acquisition.emplace_back(address,value);
    }
};
template<class Bus> struct TracedInput:Bus {
    using Bus::Bus;
    LayoutLog log;
    void MemoryWrite32(unsigned bar,unsigned address,uint32_t value) {
        log.control(address,value);
        Bus::MemoryWrite32(bar,address,value);
    }
};
struct TracedDMA:Window {
    Writes writes;
    void MemoryWrite32(unsigned bar,unsigned address,uint32_t value) {
        writes.emplace_back(address,value);
        Window::MemoryWrite32(bar,address,value);
    }
};

template<class Bus> static void observe(TracedInput<Bus> &c,const AnalogCal &cal,
        const analog::Sweep &sweep,unsigned method,unsigned tag,unsigned frames) {
    using Endpoint=TracedInput<Bus>;
    const auto n=PXIeRingLimit(method);
    auto mem=std::make_unique<uint64_t[]>(PXIeRingBytes/8);
    auto h=reinterpret_cast<PXIeRingHeader*>(mem.get());
    PXIeRingControl ack{};
    Producer out{h,&ack};
    Journal book;
    auto request=pair(Journal::sequence(source,1),tag);
    assert(book.begin(out,serialID,method,request,source,true));
    auto state=std::make_unique<Series<true,5000>>();
    auto &s=*state;
    s.producer=&out;s.finiteSource=source;s.requested=n;
    Front<Endpoint,Endpoint> front(&c,7,c,&c.available);
    assert(front.resolve(&cal,&sweep,0,tag));
    Run run(&c,7,c,s,&c.available);
    run.front=&front;
    auto collect=[&](unsigned i) {
        auto f=PXIeRingRead(h,&ack,serialID,n,i);
        assert(f && f->progress[0]==pair(i,i*step));
        c.log.samples.insert(c.log.samples.end(),std::begin(f->data),std::end(f->data));
        assert(PXIeRingAcknowledge(&ack,i));
    };
    auto transfer=[&](RingWave &w) {
        auto i=c.reads++;
        assert(!c.cmd && c.arm && !c.testMode && !w.circular && w.seek==i*step);
        if (i) collect(i-1);
        TracedDMA d;
        d.initial=d.payloadBytes=PXIeStreamWindowBytes;d.stride=PXIeRingStride;d.seek=w.seek;
        Test tx(&d,7,d,d,w.bus,&w);
        tx.run(true);
        assert(!d.cmd && w.ok() && !d.writes.empty());
        c.log.dma.insert(c.log.dma.end(),d.writes.begin(),d.writes.end());
        if (i+1==frames && frames<n) PXIeRingStop(&ack);
        c.time+=850;
    };
    run.run(true,transfer);
    assert(s.accepted && s.valid() && front.ok() && s.completed==frames && c.adc==2);
    uint64_t summary[16]{};
    s.seal(summary);
    collect(frames-1);
    assert(book.receipt(out,serialID,request) && c.log.samples.size()==frames*PXIeStreamWindowBytes/8);
    assert(h->divisor==6250 && h->trace[7]==pair(6250,PXIeStreamBlockBytes) &&
           h->control[12]>>32==6250 && uint32_t(h->trace[11])==tag);
}

static void compareLayout() {
    const auto cal=withBands(fixture());
    unsigned samples=0,writes=0;
    for (unsigned side=0;side<4;++side) {
        unsigned frames=side ? 3:1042;
        for (bool split:{false,true}) {
            const auto span=split ? 50:1000,band=split ? 300:20;
            auto sweep=frontCheck(cal,span,band,split?2000:0,split?175:0);
            auto plain=std::make_unique<TracedInput<PresetBus>>();
            auto edge=std::make_unique<TracedInput<WaitBus>>(1+side,2,2,0);
            plain->ringMode=true;plain->streamPeriodNS=edge->streamPeriodNS=5000;
            plain->serial.spanMV=edge->spanMV=span;
            plain->serial.bandMHz=edge->bandMHz=band;
            plain->serial.span1MV=edge->span1MV=split ? 2000:0;
            plain->serial.band1MHz=edge->band1MHz=split ? 175:0;
            constexpr unsigned armed=PXIeRingWaitTwenty;
            const auto key=pxieInputSetpoint((side&1) && split ? 2000:span,1,side&1,side<2,PXIeStampAPI)|(2u<<10);
            const auto tag=PXIeRingTimedMarker(armed,sweep.profile.key(),key,PXIeStampAPI);
            assert(tag);
            observe(*plain,cal,sweep,PXIeRingTwenty,0,frames);
            observe(*edge,cal,sweep,armed,tag,frames);
            auto &x=plain->log,&y=edge->log;
            assert(x.acquisition.size()>=16 && x.acquisition==y.acquisition && x.dma==y.dma);
            assert(x.samples==y.samples && edge->chosen==4 && edge->thresholdCount==4 && !edge->steps);
            writes+=unsigned(x.acquisition.size()+x.dma.size());
            samples+=unsigned(x.samples.size()*4);
        }
    }
    printf("Input vs free run: 8 matched D6250 cases, %u data-path writes, %u simulated ADC words including overlap\n",writes,samples);
}

struct Case {
    unsigned tag;
    WaitBus c;
    std::unique_ptr<uint64_t[]> mem=std::make_unique<uint64_t[]>(PXIeRingBytes/8);
    PXIeRingHeader *h=reinterpret_cast<PXIeRingHeader*>(mem.get());
    PXIeRingControl ack{};
    Producer out{h,&ack};
    Front<WaitBus,WaitBus> front;
    Case(unsigned key,unsigned at,unsigned fill=0,unsigned bad=0):
        tag((PXIeRingWaitBase|key)^rateFlag),c(key,at,fill,bad),front(&c,7,c,&c.available) {}

    void run(const AnalogCal &cal,const analog::Sweep &sweep,unsigned stop=3,std::ofstream *file=nullptr) {
        auto state=std::make_unique<Series<true,period>>();
        auto &s=*state;
        Journal book;
        const auto sequence=Journal::sequence(source,1);
        const auto request=pair(sequence,tag);
        assert(!book.begin(out,serialID,method,sequence,source,true));
        assert(!book.begin(out,serialID,PXIeRingStepForty,request,source,true));
        assert(!book.begin(out,serialID,otherMethod,request,source,true));
        assert(!book.begin(out,serialID,method,request^(1ull<<60),source,true));
        assert(!book.begin(out,serialID,method,pair(sequence,PXIeRingStepBase|1),source,true));
        assert(!book.begin(out,serialID,method,request+1,source,true));
        assert(!book.begin(out,serialID,method,request,0,true));
        assert(!book.begin(out,serialID,method,request,source,true,0,PXIeLaunchSource));
        assert(book.begin(out,serialID,method,request,source,true));
        assert(h->divisor==period*5/4 && out.stepShape() && book.stepSelector==method);
        h->divisor=PXIeRingDivisor(otherMethod);
        assert(!out.available(0) && !out.stepShape());
        h->divisor=period*5/4;
        assert(out.available(0));
        assert(!front.resolve(&cal,&sweep,141,tag));
        assert(front.resolve(&cal,&sweep,0,tag));
        s.producer=&out;s.finiteSource=source;s.requested=limit;
        Run run(&c,7,c,s,&c.available);
        run.front=&front;
        const bool quiet=c.at==timeout;
        auto take=[&](unsigned i) {
            auto f=PXIeRingRead(h,&ack,serialID,limit,i);
            assert(f && f->progress[5]==pair(i,tag) && f->progress[6]==out.stepProof[1] &&
                    f->progress[7]==out.stepProof[2] && PXIeRingAcknowledge(&ack,i));
            if (file) file->write(reinterpret_cast<const char *>(f),sizeof *f);
        };
        auto transfer=[&](RingWave &w) {
            assert(!quiet && c.arm && !c.cmd && c.armed==1 && !c.steps && !c.pulses && out.stepReady());
            const auto i=c.reads++;
            assert(c.polled==c.at+c.fill+5+i && front.gate.issued==c.at+c.fill+3 && c.checks==7);
            assert(!w.circular && w.seek==i*step);
            if (i) take(i-1);
            Window d;
            d.initial=d.payloadBytes=PXIeStreamWindowBytes;d.stride=PXIeRingStride;d.seek=w.seek;
            if (c.issue==31 && i==1) d.shift=true;
            if (c.issue==32 && !i) d.fault=1;
            Test check(&d,7,d,d,w.bus,&w);
            check.run(true);
            assert(!d.cmd && d.grants<=1);
            if (i+1==stop) PXIeRingStop(&ack);
            c.time+=850;
        };
        if (c.issue==34) PXIeRingStop(&ack);
        if (c.issue==35) PXIeDuoCancel(&ack);
        if (c.issue==36) ack.released=1;
        if (c.issue==37) ack.copied=1;
        run.run(true,transfer);
        uint64_t summary[16]{};
        s.seal(summary);
        const bool ok=!c.issue && !c.lostAt && !c.blocked;
        const auto &g=front.gate;
        const auto &r=s.control;
        if (ok!=s.accepted) {
            fprintf(stderr,"issue %u tag%x at%u fill%u polled%u stage%u flag%x error%u at%x lost%u blocked%u count%u masks %x %x %x\n",
                c.issue,tag,c.at,c.fill,c.polled,unsigned(s.stepAtStop),r.flags,unsigned(r.error),r.errorAt,c.lostAt,c.blocked,
                g.issued,g.waiting,g.transition,g.moving);
            fprintf(stderr,"front error %u ok%u ready%u total%u w%u serial%u +%u atArm%u pin%u budget%u timing%u start%u\n",
                unsigned(front.r.error),front.ok(),front.r.readyPolls,front.r.reads,front.r.writes,front.serial.writes,
                front.r.reads-front.r.readyPolls,front.atArm,g.pins,front.serial.spent,g.elapsedUS,g.stagedUS);
            fprintf(stderr,"operator reads %u writes %u idle%u ready%u conf%u status%x seen%x history%x flags%u initial%llu/%llu\n",
                r.reads,r.writes,r.idlePolls,r.readyPolls,r.configPolls,r.status,r.seen,r.history[0],unsigned(r.flags),
                (unsigned long long)r.initialRaw,(unsigned long long)r.initialRecords);
        }
        assert(ok==s.accepted && !c.cmd && !c.pulses && !c.steps && c.armed<=1 && (!quiet || !c.reads));
        const auto calls=c.access;
        run.run(true,transfer);
        assert(c.access==calls);
        if (!ok) {
            if (c.issue>=51 && c.issue<=54) assert(!c.armed && !c.reads);
            if (c.issue>=59 && c.issue<=66) assert(!c.armed && !c.reads && !c.chosen);
            if (c.issue>=55 && c.issue<=58) assert(c.armed==1 && c.chosen==4);
            assert(PXIeRingState(h)==PXIeRingRejected && !book.receipt(out,serialID,request));
            ++failed;return;
        }
        assert(s.valid() && g.passive() && g.quiet()==quiet && front.ok() && c.checks==10 && c.chosen==4);
        assert(!c.arm && c.sourceCommands==5 && c.thresholdCount==4 && !c.cap[0] && !c.cap[1]);
        std::vector<unsigned> dac;
        for (auto &cmd:c.serial) if (cmd.first==0x06561701u) dac.push_back(cmd.second);
        assert((dac==std::vector<unsigned>{0x180000u+(g.high<<4),0x190000u+(g.low<<4),0x180000u,0x190000u}));
        assert(s.completed==c.reads && s.completed==(quiet?0:stop?stop:limit));
        if (quiet) {
            assert(PXIeRingState(h)==PXIeRingNoStart && out.waitExpired() && !out.stepReady() && !out.next &&
                   !s.requestedStop && c.polled==22 && !s.stop2 && !PXIeRingRead(h,&ack,serialID,limit,0));
            ++expired;
        } else {
            assert(!book.receipt(out,serialID,request) && PXIeRingState(h)==PXIeRingDone);
            take(c.reads-1);
            ++passed;
        }
        assert(book.receipt(out,serialID,request) && !book.receipt(out,serialID,request^(1ull<<34)));
        const unsigned other=PXIeRingDivisor(otherMethod);
        const unsigned original=h->divisor;
        h->divisor=other;
        assert(!book.receipt(out,serialID,request));
        out.stepSelector=otherMethod;
        assert(!book.receipt(out,serialID,request));
        out.stepSelector=method;
        h->divisor=original;
        for (auto word:{&h->summary[3],&h->summary[5],&h->trace[7]}) {
            *word^=1;
            assert(!book.receipt(out,serialID,request));
            *word^=1;
        }
        h->control[12]^=1ull<<32;
        assert(!book.receipt(out,serialID,request));
        h->control[12]^=1ull<<32;
        assert(book.receipt(out,serialID,request));
        for (auto i:{11,12,13}) {
            h->trace[i]^=1;
            assert(!book.receipt(out,serialID,request));
            h->trace[i]^=1;
        }
        if (quiet) {
            for (unsigned i=0;i<16;++i) {
                h->summary[i]^=1;
                assert(!book.receipt(out,serialID,request));
                h->summary[i]^=1;
            }
            // Cancellation or stale acknowledgements after the driver's
            // final release store must still prevent a zero-window commit.
            for (auto field:{&ack.copied,&ack.stop,&ack.released,&ack.cancel,&h->offered}) {
                *field=1;
                assert(!out.waitExpired() && !book.receipt(out,serialID,request));
                *field=0;
            }
            h->state=PXIeRingDone;
            assert(!book.receipt(out,serialID,request));
            h->state=PXIeRingNoStart;
        }
        assert(book.receipt(out,serialID,request));
        if (file) {
            file->write(reinterpret_cast<const char *>(h),sizeof *h);
            uint64_t fields[]={front.key(),front.profile.bias[0][0],front.profile.bias[1][0],
                front.profile.cap[0],front.profile.cap[1],front.serial.commands,front.serial.writes,
                front.armEvidence(),front.r.readyPolls,front.serial.spent,front.setupUS,front.releaseUS,
                front.checks,front.returned,front.phase,uint32_t(front.r.error),front.ok(),g.issued};
            file->write(reinterpret_cast<const char *>(fields),sizeof fields);
            unsigned written=0;
            assert(g.publish([&](const char *key,uint64_t value) {
                assert(!strncmp(key,"PXIeRingFrontEdge",17));
                file->write(reinterpret_cast<const char *>(&value),8);
                ++written;return true;
            }) && written==11+g.issued && file->good());
        }
        book.finish(out);
        assert(book.closed==1 && !book.ready());
    }
};

// The fixed midpoints in AnalogBus describe the synthetic test board.
static void ranges(const AnalogCal &cal,std::ofstream &file) {
    static_assert(PXIePresets==30);
    uint32_t trials=0,denied=0;
    for (unsigned a=0;a<PXIePresets;++a) for (unsigned b=0;b<PXIePresets;++b) {
        PXIeTomicPreset x{},y{};
        const auto aa=pxieTomicPresetAt(a),bb=pxieTomicPresetAt(b);
        const auto preset=pxieTomicSweepKey(aa,bb,PXIeStampAPI);
        assert(pxieTomicPreset(aa,PXIeStampAPI,&x) && pxieTomicPreset(bb,PXIeStampAPI,&y));
        RangeBus p(cal,x,y);
        analog::Sweep sweep;
        analog::Qualify<RangeBus,RangeBus>(&p,7,p,sweep,&p.available).run(&cal,preset);
        if (!sweep.ok()) fprintf(stderr,"sweep %u/%u stage=%u error=%u fill=%u mask=%u/%u first=%d/%d/%d/%d bias=%u/%u\n",
            a,b,sweep.stage,unsigned(sweep.control.error),sweep.filled,sweep.mask[0],sweep.mask[1],
            sweep.sum(0,0),sweep.sum(0,1),sweep.sum(0,2),sweep.sum(0,3),
            sweep.profile.bias[0][0],sweep.profile.bias[1][0]);
        assert(sweep.ok() && sweep.profile.key()==preset);
        for (unsigned j=0;j<PXIeSenseGridCount;++j) {
            const auto key=pxieSenseGridKey(j);
            PXIeSenseChoice choice{};
            const unsigned i=(key<=32 ? key-1:key-256)&1;
            const bool ok=pxieSenseChoice(key,i?y.rangeMV:x.rangeMV,&choice);
            const auto marker=PXIeRingTimedMarker(method,preset,key,PXIeStampAPI);
            const uint32_t bits=preset==1000 ? (0x5160b600u|key):(0x5a000000u|(preset<<9)|key);
            assert(marker==(ok ? bits^rateFlag:0));
            assert(!PXIeRingTimedMarker(PXIeRingWaitTwenty,preset,key,0x516000cc));
            assert(!PXIeRingGateMatches(otherMethod,marker));
            assert(PXIeRingWaitChoice(marker)==(ok ? key:0));
            assert(PXIeRingWaitMarker(preset,key,0x516000ca)==(preset==1000 ? bits:0u));
            assert(!PXIeRingWaitMarker(preset,key|0x400,PXIeRingRangeWaitAPI));
            assert(!PXIeRingWaitMarker(preset,key|0x10000,PXIeStampAPI));
            assert(PXIeRingWaitPreset(bits)==(ok ? preset:0));
            assert(PXIeRingWaitChoice(bits)==(ok ? key:0));
            assert(!PXIeRingWaitChoice(bits|(1ull<<32)));
            if (!ok) {++denied;continue;}
            assert(i==choice.input && PXIeRingGateMatches(method,marker) && !PXIeRingGateMatches(PXIeRingStepForty,marker));
            auto candidate=sweep.profile;
            StepStart start{};
            assert(start.configure(cal,candidate,marker));
            assert(start.channel==i && start.rising==choice.rising && start.matches(candidate));
            assert(!start.configure(cal,candidate,bits) && !start.quiet());
            const auto center=uint64_t(start.pre[0])|(uint64_t(start.pre[1])<<16);
            uint64_t row[2]={pair(marker,start.low|(start.high<<16)),center|(uint64_t(candidate.cap[0])<<32)|
                                                                  (uint64_t(candidate.cap[1])<<48)};
            file.write(reinterpret_cast<char *>(row),sizeof row);
            ++trials;
        }
        // Alias encodings or an unselected input with a changed bandwidth
        // must be rejected even when the comparator codes are unchanged.
        const auto cross=pxieTomicSweepKey(aa,pxieTomicPresetAt((b+10)%PXIePresets),PXIeStampAPI);
        StepStart stale{};
        auto copy=sweep.profile;
        assert(!stale.configure(cal,copy,PXIeRingWaitMarker(cross,1,PXIeStampAPI)));
        assert(!PXIeRingWaitPreset(0x5a000000u|(1000u<<9)|1u));
        if (preset!=1000) {
            assert(!stale.configure(cal,copy,PXIeRingWaitBase|1u));
            assert(!stale.configure(cal,copy,PXIeRingStepBase|1u));
        }
        auto simulate=[&](unsigned key,bool quiet,bool full) {
            auto sample=std::make_unique<Case>(key,quiet?timeout:2,quiet?0:2);
            sample->tag=PXIeRingTimedMarker(method,preset,key,PXIeStampAPI);
            auto &c=sample->c;
            c.spanMV=x.rangeMV;c.span1MV=y.rangeMV;
            c.bandMHz=x.bandMHz;c.band1MHz=y.bandMHz;
            sample->run(cal,sweep,full?0:3,&file);
        };
        simulate(1+((a*3+b)&7),true,false);
        if (b==a || b==(a+11)%30) simulate(1+(a%4)*2+unsigned(a!=b),false,a==0 && b==11);
    }
    assert(trials+denied==900*PXIeSenseGridCount && expired==900 && passed==60 && !failed && file.good());
    printf("Stream ranges: %u calibrated selectors, %u fractional rejections, %u quiet and %u DMA runs\n",
           trials,denied,expired,passed);
}

// Compare every channel / direction / 0.25% index / width. The other
// input affects its own center and capacitor, never the comparator DACs.
static void levels(const AnalogCal &cal,std::ofstream &file,std::ofstream &evidence) {
    // Emit an independent companion with the ADC readback and the
    // preflight FIFO sweep. The ring contains only the arm/stop receipt.
    auto send=[&](const auto &v) {evidence.write(reinterpret_cast<const char *>(&v),sizeof v);};
    auto chip=std::make_unique<Chip>();
    auto trim=exercise(*chip,cal,true);
    uint64_t meta[16]{};
    trim.encode(meta,serialID);send(meta);
    unsigned accepted=0,excluded=0,legacy=0;
    unsigned widths[]={0,1,5,10};
    for (unsigned a=0;a<PXIePresets;++a) for (unsigned b=0;b<PXIePresets;++b) {
        PXIeTomicPreset x{},y{};
        const auto aa=pxieTomicPresetAt(a),bb=pxieTomicPresetAt(b);
        const auto preset=pxieTomicSweepKey(aa,bb,PXIeStampAPI);
        assert(pxieTomicPreset(aa,PXIeStampAPI,&x) && pxieTomicPreset(bb,PXIeStampAPI,&y));
        RangeBus p(cal,x,y);
        analog::Sweep sweep;
        analog::Qualify<RangeBus,RangeBus>(&p,7,p,sweep,&p.available).run(&cal,preset);
        assert(sweep.ok() && sweep.profile.key()==preset);
        sweep.encode(meta,serialID);send(meta);
        for (const auto &frame:sweep.frame) send(frame.raw);
        for (unsigned side=0;side<4;++side) for (int step=-100;step<=100;++step) {
            const unsigned i=side&1,mv=i?y.rangeMV:x.rangeMV;
            const bool rising=side<2;
            const unsigned base=pxieInputSetpoint(mv,step,i,rising,PXIeStampAPI);
            assert(base && base<=65535);
            unsigned active=0;
            for (unsigned w=0;w<4;++w) {
                const int rearm=step+(rising ? -4:4)*int(widths[w]);
                const auto key=base|(w<<10);
                const auto tag=PXIeRingTimedMarker(method,preset,key,PXIeStampAPI);
                const auto packed=0x60000000u|(preset<<12)|(w<<10)|(unsigned(step+100)<<2)|side;
                const auto old=PXIeRingWaitMarker(preset,key,PXIeRingRangeWaitAPI);
                if (rearm < -110 || rearm>110) {
                    assert(!old && !tag && !PXIeRingWaitChoice(packed));
                    ++excluded;
                    continue;
                }
                assert(tag && ((old && (old^rateFlag)==tag && !PXIeRingWaitChoice(packed^rateFlag)) ||
                               (!old && tag==(packed^rateFlag))));
                assert(PXIeRingWaitChoice(tag)==key && PXIeRingWaitPreset(tag)==preset);
                assert(PXIeRingGateMatches(method,tag) && !PXIeRingGateMatches(otherMethod,tag));
                assert(!PXIeRingWaitMarker(preset,key|(1ull<<24),PXIeStampAPI));
                assert(!PXIeRingWaitChoice(tag|(1ull<<32)));
                legacy+=old!=0;
                StepStart start{};
                auto profile=sweep.profile;
                if (!start.configure(cal,profile,tag)) {
                    fprintf(stderr,"Rejected %u/%u side%u index%d width%u key%x\n",a,b,side,step,w,key);
                    assert(false);
                }
                assert(start.channel==i && start.rising==rising && start.matches(profile));
                assert(start.pre[0]==sweep.profile.bias[0][0] && start.pre[1]==sweep.profile.bias[1][0]);
                const auto current=rising ? start.high:start.low;
                if (!w) active=current;
                assert(active==current);
                if (a==b) {
                    uint32_t row[3]={key,tag,start.low|(start.high<<16)};
                    file.write(reinterpret_cast<const char *>(row),sizeof row);
                }
                ++accepted;
            }
        }
        for (unsigned n=201;n<=255;++n) {
            const auto bad=0x60000000u|(preset<<12)|(n<<2);
            assert(!PXIeRingWaitChoice(bad) && !PXIeRingWaitPreset(bad));
        }
        auto simulate=[&](unsigned side,int step,unsigned w,bool quiet,bool full) {
            const auto span=(side&1)?y.rangeMV:x.rangeMV;
            const auto key=pxieInputSetpoint(span,step,side&1,side<2,PXIeStampAPI)|(w<<10);
            // The test bus selects the source without looking at the tag.
            auto sample=std::make_unique<Case>(1+side,quiet?timeout:2,quiet?0:2);
            sample->tag=PXIeRingTimedMarker(method,preset,key,PXIeStampAPI);
            auto &c=sample->c;
            c.spanMV=x.rangeMV;c.span1MV=y.rangeMV;
            c.bandMHz=x.bandMHz;c.band1MHz=y.bandMHz;
            assert(sample->tag && c.channel==(side&1) && c.rising==(side<2));
            sample->run(cal,sweep,full?0:3,&file);
        };
        simulate((a+2*b)%4,a==b?0:int((27*a+13*b)%135)-67,(a+b)%4,true,false);
        if (a==b || b==(a+11)%30)
            simulate((a%2)*2+(a!=b),a%3 ? 1:-1,(a+b/2)%4,false,a==0 && b==11);
    }
    assert(accepted==2750400 && excluded==144000 && legacy==185040);
    assert(expired==900 && passed==60 && !failed && file.good());
    printf("Input grid: %u comparisons incl %u original, %u rearm rejections, %u quiet, %u streams\n",
           accepted,legacy,excluded,expired,passed);
}

int main(int argc,char **argv) {
    static_assert(PXIeRingWaitForty==0x3f028 && PXIeRingWaitTwenty==0x3f029);
    assert(PXIeRingPeriodNS(method)==period && PXIeRingLimit(method)==1042);
    assert(PXIeRingDivisor(method)==period*5/4 && !PXIeDuoSelector(method));
    if (argc==2 && !strcmp(argv[1],"--layout")) {compareLayout();return 0;}
    const bool grid=argc==3 && (!strcmp(argv[2],"--levels") || !strcmp(argv[2],"--levels-numeric"));
    const bool extended=grid || (argc==3 && (!strcmp(argv[2],"--ranges") || !strcmp(argv[2],"--ranges-numeric")));
    const bool numeric=argc==3 && (!strcmp(argv[2],"--levels-numeric") || !strcmp(argv[2],"--numeric") || !strcmp(argv[2],"--ranges-numeric"));
    // The mV preview also exercises an AC / 50 ohm split. Only the
    // synthetic grid gets extra cells. Numeric archives stay byte-exact.
    auto cal=extended && !numeric ? withBands(grid ? terminatedBands(fixture()):tableFixture()):tableFixture();
    if (numeric) {
        assert(fread(cal.image,1,sizeof cal.image,stdin)==sizeof cal.image && fgetc(stdin)==EOF);
        resealModel(cal);
    } else assert(argc<=2 || extended);
    AnalogBus prep;
    analog::Sweep sweep;
    analog::Qualify<AnalogBus,AnalogBus>(&prep,7,prep,sweep,&prep.available).run(&cal);
    assert(sweep.ok());
    std::ofstream file;
    if (argc>=2) {
        file.open(argv[1],std::ios::binary);
        uint64_t header[16]{};
        cal.elapsed=7011;cal.encode(header,serialID);
        file.write(reinterpret_cast<char *>(header),sizeof header);
        file.write(reinterpret_cast<char *>(cal.image),sizeof cal.image);
    }
    if (grid) {
        std::ofstream evidence(std::string(argv[1])+".plans",std::ios::binary);
        levels(cal,file,evidence);
        evidence.close();
        assert(evidence.good());
        return 0;
    }
    if (extended) {ranges(cal,file);return 0;}
    for (unsigned k=0;k<1024;++k) {
        const unsigned value=PXIeRingWaitBase|k;
        const auto n=k&511u;
        assert(PXIeRingWaitChoice(value)==(pxieSenseKeyValid(n,PXIeStampAPI)?n:0));
        assert(!PXIeRingWaitChoice(value|(1ull<<32)) && !PXIeRingWaitChoice(k));
    }
    for (unsigned n=0;n<PXIeSenseGridCount;++n) {
        const unsigned k=pxieSenseGridKey(n);
        auto trial=std::make_unique<Case>(k,timeout);
        if (n<4) {
            trial->c.activeStart=0x47;
            trial->c.releasedStart=0x3c076+(n&1);
        }
        trial->run(cal,sweep,0,argc>=2?&file:nullptr);
    }
    for (unsigned i=0;i<=20;++i) {
        const auto k=pxieSenseGridKey(i*12);
        auto trial=std::make_unique<Case>(k,i,i==20 ? 8:i%9);
        if (i<4) {
            trial->c.activeStart=0x47;
            trial->c.releasedStart=0x3c076+(i&1);
        }
        trial->run(cal,sweep,i==0||i==20 ?0:3,argc>=2?&file:nullptr);
    }
    for (unsigned bad=51;bad<=66;++bad) {
        std::make_unique<Case>(9,timeout,0,bad)->run(cal,sweep);
        std::make_unique<Case>(9,4,4,bad)->run(cal,sweep);
    }
    // Completion would require a 32nd sample. Never reuse bit zero.
    std::make_unique<Case>(9,20,9,33)->run(cal,sweep);
    for (unsigned bad=34;bad<=37;++bad) std::make_unique<Case>(9,timeout,0,bad)->run(cal,sweep);
    for (unsigned bad=1;bad<=32;++bad) {
        const bool active=(bad>=13 && bad<=16) || (bad>=20 && bad<=23) || bad==27 || bad>=30;
        std::make_unique<Case>(9,active?4:timeout,active?4:0,bad)->run(cal,sweep);
    }
    for (unsigned n:{5u,timeout}) {
        auto trial=std::make_unique<Case>(9,n,4);
        trial->run(cal,sweep);
        for (unsigned i=1;i<=trial->c.access;++i) {
            auto test=std::make_unique<Case>(9,n,4);
            test->c.lostAt=i;test->run(cal,sweep);
            assert(test->c.gone);
        }
        for (unsigned i=1;i<=trial->c.ready;++i) {
            auto test=std::make_unique<Case>(9,n,4);
            test->c.blocked=i;test->run(cal,sweep);
        }
    }
    printf("Edge wait: %u started, %u quiet without waveform, %u total faults, no injected stimulus\n",passed,expired,failed);
}
