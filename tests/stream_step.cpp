#include "stream_bus.hpp"
#include "edge_bus.hpp"
#include "band_fixture.hpp"
#include <cstring>
#include <string>
using namespace topaz::stream;
constexpr uint64_t serialID=0x1c8;
constexpr unsigned method=PXIeRingStepForty;
constexpr unsigned limit=PXIeRingFourCount;
constexpr unsigned source=PXIeRingAfterFront;

struct StepBus:InputBus {
    // Independent status observation. Never change the selector write.
    unsigned activeStart=0x46,releasedStart=0x3c076;
    unsigned issue=0,chosen=0,guard=0,polled=0,reads=0,copied=0;
    unsigned dac[2]{32768,32768},center[2]{},frozen=0;
    uint64_t moved=0;
    StepBus(unsigned key,unsigned bad):InputBus(false),issue(bad) {
        PXIeTomicEdgeChoice v{};
        assert(pxieTomicEdgeChoice(key,&v));
        channel=v.input; rising=v.rising;
        ringMode=true;streamPeriodNS=10000;
    }
    void delayUS(unsigned us) {
        assert(cmd==2 && us>0 && us<=50000);
        time+=us;
        if (issue==23 && arm && us==2000) --time;
        if (issue==24 && arm && steps && us==30000) --time;
        if (issue==25 && steps==2 && us==30000) time+=15100;
        if (issue==26 && !arm && us==30000 && !armed) time+=100000;
    }
    unsigned cursor() const {return moved ? 64+unsigned((time-moved)*8/10&~63ull):0;}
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
        if (a==0x20a30) {
            if (issue==4+guard) *v=1;
            ++guard;
        }
        if (a==0x20a34 && issue==14) *v=1;
        if (a==0x20a10 && issue==15 && guard>=4) *v=0x120;
        if (a==0x201a0 && arm) {
            *v=steps==2 ?5:2;
            if ((issue==16 && !steps) || (issue==17 && steps==1)) *v=5;
            if (issue==18 && steps==2) *v=2;
            if (issue==19 && polled==7) *v=3;
            if (issue==20 && polled==9) *v=3;
            ++polled;
        }
        if (a==0x2109c && armed) {
            *v=arm ? cursor():frozen;
            if (issue==21 && steps==1) *v=64;
            if (issue==22 && steps==2) *v=128;
            if (issue==27 && polled==9) *v|=2;
            if (issue==28 && polled==10) *v=64;
            if (issue==29 && polled==8) *v=UINT32_MAX-1;
            if (issue==30 && !arm) *v=0;
        }
        if (a==0x210a4 && armed) *v=issue==31 && steps==2;
        if (a==0x201f8 && issue==32 && polled==8) *v=0xc01;
        if (a==0x201f8 && issue==33 && polled==11) *v=0;
        if (a==0x201f8 && issue==34 && polled==12) *v=0xc02;
        if (a==0x20e00 && issue==35 && armed && !arm) *v=0x11df;
        if (a==0x20e00 && issue==36 && *v==0x11df) *v=0;
        if (a==0x20e58 && issue==37 && arm && steps) *v=0;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(cmd==2 && !gone && a!=0x20a10 && a!=0x20a30 && a!=0x20a34 && a!=0x20b1c);
        if (a==0x20a50 && select==4) {
            assert(!arm && (v==0x10000 || v==0x10148 || v==0x10048 || v==0x4000));
            ++chosen;
            reg(a)=v;
            return;
        }
        if (a==trig::rx && v==0x18000) {RecordBus::MemoryWrite32(b,a,v);return;}
        if (a==0x20e54 && v==0x065a1701) {
            const auto i=(low>>16)&1,code=low&0xffff;
            if (arm) {
                assert(chosen==2 && sourceSet && sourceCommands==4 && thresholdCount==2);
                assert(steps<2 && i==(steps?channel:1-channel) && code==center[i]);
                assert(rising ? code>dac[i]:code<dac[i]);
                dac[i]=code;
                ++commands;
                serial.emplace_back(v,low);
                if (++steps==2) moved=time;
                return;
            }
            dac[i]=code;
        }
        if (a==0x20184 && v==1) {
            assert(sourceSet && !armed && chosen==2 && reg(0x20e00)==0x11df);
            assert(dac[0]!=center[0] && dac[1]!=center[1]);
        }
        const bool running=arm;
        InputBus::MemoryWrite32(b,a,v);
        if (running && !arm) frozen=cursor();
    }
};

static unsigned passed=0,failed=0;
struct Trial {
    static constexpr unsigned sequence=Journal::sequence(source,1);
    unsigned key,tag;
    uint64_t request;
    StepBus c;
    Journal book{};
    std::unique_ptr<uint64_t[]> mem=std::make_unique<uint64_t[]>(PXIeRingBytes/8);
    PXIeRingHeader *h=reinterpret_cast<PXIeRingHeader*>(mem.get());
    PXIeRingControl ack{};
    Producer out{h,&ack};
    Front<StepBus,StepBus> front;
    Trial(unsigned k,unsigned issue):key(k),tag(PXIeRingStepBase|k),request(pair(sequence,tag)),
        c(k,issue),front(&c,7,c,&c.available) {}

    void run(const AnalogCal &cal,const analog::Sweep &sweep,unsigned stop,std::ofstream *file=nullptr) {
        auto state=std::make_unique<Series<true,10000>>();
        auto &s=*state;
        assert(!book.begin(out,serialID,method,sequence,source,true));
        assert(!book.begin(out,serialID,PXIeRingForty,request,source,true));
        assert(!book.begin(out,serialID,method,request,source,false));
        assert(!book.begin(out,serialID,method,request,0,true));
        assert(!book.begin(out,serialID,method,request|1ull<<16,source,true,1));
        assert(!book.begin(out,serialID,method,request,source,true,0,PXIeLaunchSource));
        assert(!book.begin(out,serialID,method,request+1,source,true));
        assert(!book.begin(out,serialID,method,request^(1ull<<63),source,true));
        assert(book.begin(out,serialID,method,request,source,true));
        assert(!front.resolve(&cal,&sweep,0,tag^0x100));
        assert(!front.resolve(&cal,&sweep,141,tag));
        assert(front.resolve(&cal,&sweep,0,tag));
        s.producer=&out;
        s.finiteSource=source;
        s.requested=limit;
        for (unsigned i=0;i<2;++i) c.center[i]=front.profile.bias[i][analog::center];
        Run run(&c,7,c,s,&c.available);
        if (c.issue!=38) run.front=&front;
        if (c.issue==39) out.stepTag^=1;
        if (c.issue==40) out.stepProof[0]=1;
        if (c.issue==41) s.previousStop=64;
        if (c.issue==42) front.profile.high[c.channel]^=1;
        if (c.issue==43) h->divisor=6250;
        if (c.issue==44) s.requested=PXIeRingMaxCount;
        auto take=[&](unsigned i) {
            const auto f=PXIeRingRead(h,&ack,serialID,limit,i);
            assert(f && f->progress[0]==pair(i,i*step));
            assert(f->progress[5]==pair(i,tag));
            assert(f->progress[6]==front.gate.levels() && f->progress[7]==front.gate.point(8));
            if (file) file->write(reinterpret_cast<const char *>(f),sizeof *f);
            assert(PXIeRingAcknowledge(&ack,i));
            ++c.copied;
        };
        auto transfer=[&](RingWave &w) {
            const auto i=c.reads++;
            assert(!c.cmd && c.arm && c.armed==1 && c.polled==11+i && c.steps==2 && c.moved);
            assert(out.stepReady() && front.gate.started() && front.gate.pins==31 && c.guard==7);
            assert(!c.pulses && c.dac[0]==c.center[0] && c.dac[1]==c.center[1]);
            assert(!w.circular && w.seek==i*step && w.streamBlock==i);
            assert(c.time-c.moved>=(1152+3840*(i+1))*10);
            if (i) take(i-1);
            Window d;
            d.initial=d.payloadBytes=PXIeStreamWindowBytes;
            d.stride=PXIeRingStride;
            d.seek=w.seek;
            if (c.issue==45 && i==1) d.shift=true;
            if (c.issue==46 && !i) d.fault=1;
            Test check(&d,7,d,d,w.bus,&w);
            check.run(true);
            assert(!d.cmd && d.grants<=1);
            if (i+1==stop) PXIeRingStop(&ack);
            c.time+=850;
        };
        run.run(true,transfer);
        uint64_t summary[16]{};
        s.seal(summary);
        const bool ok=!c.issue && !c.lostAt && !c.blocked;
        if (ok!=s.accepted) {
            fprintf(stderr,"case %u key %u lost %u blocked %u front %u,%u %u %u %u %u +%u w%u serial %u thresholds %u %u time %u release %u\n",
                c.issue,key,c.lostAt,c.blocked,front.phase,unsigned(front.r.error),front.gate.pins,front.gate.issued,
                front.r.reads,front.r.readyPolls,front.r.reads-front.r.readyPolls,front.r.writes,front.serial.writes,
                front.gate.low,front.gate.high,front.serial.spent,front.releaseUS);
            fprintf(stderr,"stream %u stage %u error %u at %x state %u flags %x complete %u moved %llu frozen %u polls %u\n",
                s.accepted,unsigned(s.stepAtStop),unsigned(s.control.error),s.control.errorAt,s.control.state,s.control.flags,
                s.completed,(unsigned long long)c.moved,c.frozen,s.startupPolls);
        }
        assert(ok==s.accepted && !c.cmd && !c.pulses && c.armed<=1);
        const auto trials=c.access;
        run.run(true,transfer);
        assert(c.access==trials && !front.apply());
        if (!ok) {
            if (c.issue>=51 && c.issue<=54) assert(!c.armed && !c.reads);
            if (c.issue>=59 && c.issue<=66) assert(!c.armed && !c.reads && !c.chosen);
            if (c.issue>=55 && c.issue<=58) assert(c.armed==1 && c.chosen==4);
            assert(PXIeRingState(h)==PXIeRingRejected && !book.receipt(out,serialID,request));
            if ((c.issue>=16 && c.issue<=29) || (c.issue>=37 && c.issue<=44)) assert(!c.reads);
            if (c.issue==37) assert(front.serial.uncertain && !c.arm && c.chosen==4);
            ++failed;
            return;
        }
        assert(s.accepted && front.ok() && s.valid() && !c.arm && c.guard==10 && c.chosen==4);
        assert(c.reg(0x20e00)==0x10df && c.reg(0x20a50)==0x4000 && c.thresholdCount==4);
        assert(c.sourceCommands==5 && c.polled==11+s.completed && c.reads==s.completed && c.steps==2);
        assert(s.completed==(stop?stop:limit) && (stop!=0)==s.requestedStop);
        assert(c.dac[0]==32768 && c.dac[1]==32768 && !c.cap[0] && !c.cap[1]);
        assert(out.stepReady() && h->trace[11]==front.gate.anchor());
        assert(!book.receipt(out,serialID,request));
        take(c.reads-1);
        assert(book.receipt(out,serialID,request));
        assert(!book.receipt(out,serialID,sequence) && !book.receipt(out,serialID,request^(1ull<<32)));
        for (unsigned j=11;j<=13;++j) for (unsigned i=0;i<64;++i) {
            h->trace[j]^=1ull<<i;
            assert(!book.receipt(out,serialID,request));
            h->trace[j]^=1ull<<i;
        }
        if (file) {
            file->write(reinterpret_cast<const char *>(h),sizeof *h);
            uint64_t fields[]={front.key(),c.center[0],c.center[1],front.profile.cap[0],front.profile.cap[1],
                front.serial.commands,front.serial.writes,front.armEvidence(),front.r.readyPolls,front.serial.spent,
                front.setupUS,front.releaseUS,front.checks,front.returned,front.phase,uint32_t(front.r.error),front.ok()};
            file->write(reinterpret_cast<const char *>(fields),sizeof fields);
            unsigned written=0;
            assert(front.gate.publish([&](const char *name,uint64_t value) {
                assert(!strncmp(name,"PXIeRingFrontStep",17));
                file->write(reinterpret_cast<const char *>(&value),8);
                ++written;return true;
            }) && written==21 && file->good());
        }
        book.finish(out);
        assert(book.closed==1 && !book.ready());
        ++passed;
    }
};

int main(int argc,char **argv) {
    // Cover each encodable pair and unrecognized post-setup observations.
    unsigned matches=0;
    for (unsigned a:{0u,2u,0x4000u,0x3c076u,0x47u,0xffffffffu}) {
        for (unsigned b:{0u,2u,0x4000u,0x3c076u,0x3c077u,0x47u,0xffffffffu}) {
            StepStart g;
            g.state[0]=a;g.afterSetup=b;
            const unsigned code=PXIeRingSetupPair(a,b);
            if (code) {
                assert(g.setupWord()==(code|0x51b00000u));
                assert((code&0xffff)==a && (code>>16)<=4);
                assert((code>>16)==(b==0 ? 1u:b==2 ? 2u:b==0x4000 ? 3u:4u));
                assert(a==0 || a==2 || a==0x4000);
                assert(b==a || b==0x4000 || (a==2 && b==0x3c076));
                ++matches;
            } else assert(!g.setupWord());
        }
    }
    assert(matches==6);
    static_assert(method==0x3f027 && limit==1042 && sizeof(PXIeRingHeader)==424);
    for (unsigned k=0;k<=255;++k) {
        const unsigned value=PXIeRingStepBase|k;
        assert(PXIeRingStepChoice(value)==((k==1 || k==2 || k==67 || k==68)?k:0));
        assert(!PXIeRingStepChoice(value|(1ull<<32)) && !PXIeRingStepChoice(k));
    }
    auto cal=tableFixture();
    if (argc==3) {
        assert(!strcmp(argv[2],"--numeric"));
        assert(fread(cal.image,1,sizeof cal.image,stdin)==sizeof cal.image && fgetc(stdin)==EOF);
        resealModel(cal);
    } else assert(argc<=2);
    AnalogBus prep;
    analog::Sweep sweep;
    analog::Qualify<AnalogBus,AnalogBus>(&prep,7,prep,sweep,&prep.available).run(&cal);
    assert(sweep.ok());
    std::ofstream file;
    if (argc>=2) {
        file.open(argv[1],std::ios::binary);
        uint64_t header[16]{};
        cal.elapsed=7011;
        cal.encode(header,serialID);
        file.write(reinterpret_cast<char *>(header),sizeof header);
        file.write(reinterpret_cast<char *>(cal.image),sizeof cal.image);
    }
    for (auto k:{1u,2u,67u,68u}) {
        for (unsigned n:{3u,0u}) {
            auto trial=std::make_unique<Trial>(k,0);
            if (n) {
                trial->c.activeStart=0x47;
                trial->c.releasedStart=0x3c076+(k&1);
            }
            trial->run(cal,sweep,n,argc>=2 ? &file:nullptr);
        }
    }
    for (unsigned bad=51;bad<=66;++bad) std::make_unique<Trial>(bad&1 ? 1:68,bad)->run(cal,sweep,3);
    for (unsigned bad=1;bad<=46;++bad) std::make_unique<Trial>(bad&1 ? 1:68,bad)->run(cal,sweep,3);
    auto example=std::make_unique<Trial>(2,0);
    example->run(cal,sweep,3);
    for (unsigned i=1;i<=example->c.access;++i) {
        auto trial=std::make_unique<Trial>(2,0);
        trial->c.lostAt=i;
        trial->run(cal,sweep,3);
        assert(trial->c.gone);
    }
    for (unsigned i=1;i<=example->c.ready;++i) {
        auto trial=std::make_unique<Trial>(2,0);
        trial->c.blocked=i;
        trial->run(cal,sweep,3);
    }
    printf("Step start: %u passes, %u lost reads, %u serial stalls, %u total faults, 0 pulses\n",
        passed,example->c.access,example->c.ready,failed);
}
