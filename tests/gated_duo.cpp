#include "stream_preset_bus.hpp"
#include "trim_bus.hpp"
#include <cstring>
#include <string>
#include "shared_profile.hpp"
#include "sweep_bus.hpp"

namespace launch=topaz::launch;
constexpr unsigned windows=coupled::count;
constexpr uint64_t epoch=10000000,readyUS=epoch+120000;
enum class Problem { none,cancel,late,invalidTicket,unexpected,staleMode,wrongRole,early,clock,stall,
                     load,loadReady,loadReturn,route,echo,badRelease,terminal,skew,lateStart,event,shortDelay,pin,seam,cancelDMA,
                     firstState,firstCursor,firstEvent,serialOther,serialSource,shortOther,shortSource,
                     preArmSlip,midLoad,sourceTerminal };

struct Endpoint:InputBus {
    std::unique_ptr<uint64_t[]> output=std::make_unique<uint64_t[]>(PXIeRingBytes/8);
    std::unique_ptr<uint64_t[]> control=std::make_unique<uint64_t[]>(PXIeRingPage/8);
    PXIeRingHeader *h=reinterpret_cast<PXIeRingHeader *>(output.get());
    PXIeRingControl *ctl=reinterpret_cast<PXIeRingControl *>(control.get());
    PXIeBarrier *gates=PXIeDuoStartGates(ctl);
    Producer out{h,ctl};
    Journal book{};
    using State=Series<true,5000,coupled::flow,coupled::flow>;
    coupled::Slot schedule{};
    std::unique_ptr<State> recording=std::make_unique<State>();
    const bool sender;
    const uint64_t id;
    const uint32_t role,choice,edge;
    uint32_t held=0;
    unsigned frozen=0,lines=0,chosen=0,stop=0,copied=0,polled=0,reads=0,active=0;
    Problem fault;
    unsigned slot;
    unsigned dac[2]{32768,32768},center[2]{};
    bool stepMode() const {return PXIeDuoStepRole(role)!=0;}
    bool drivesStep() const {return sender && stepMode();}
    uint64_t readyAt() const {return readyUS+(stepMode()?62000:0);}
    FILE *file=nullptr;

    Endpoint(bool first,uint32_t preset,unsigned key,unsigned start,Problem issue=Problem::none,unsigned n=0):
        InputBus(false),sender(first),id(first?0x721:0x722),
        role(PXIeDuoGateTag(first,preset,key,PXIeStampAPI)),choice(key),edge(start),fault(issue),slot(n) {
        PXIeTomicEdgeChoice x{};
        assert(role);
        if (stepMode()) assert(pxieTomicEdgeChoice(key&255u,&x));
        else if (key<4096) assert(pxieTomicEdgeChoice(key,&x));
        else {x.input=key&1u;x.rising=!(key&2u);}
        PXIeTomicPreset a{},b{};
        assert(pxieTomicPreset(pxieTomicSweepMember(preset,PXIeStampAPI,0),PXIeStampAPI,&a));
        assert(pxieTomicPreset(pxieTomicSweepMember(preset,PXIeStampAPI,1),PXIeStampAPI,&b));
        spanMV=a.rangeMV;span1MV=b.rangeMV;bandMHz=a.bandMHz;band1MHz=b.bandMHz;
        channel=x.input;rising=x.rising;
        ringMode=true;streamPeriodNS=5000;
        time=epoch;reg(0x20e00)=0x10df;
    }
    bool moving() const {return edge && time>=readyAt()+edge;}
    unsigned position() const {
        return !moving()?0:64+unsigned((time-readyAt()-edge)*8/5&~63ull);
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        InputBus::MemoryRead32(b,a,v);
        time+=3;
        if (gone || *v==UINT32_MAX) return;
        if (a==launch::input) {
            *v=!chosen ? 2:chosen==(sender?3u:2u)?(sender?0x46:3):0x3c076;
            if (fault==Problem::route && chosen && !armed) *v=0x1234;
            if (fault==Problem::badRelease && !arm && armed) *v=0x1234;
        }
        if (a==launch::pfi1 && fault==Problem::pin && arm) *v=1;
        if (a==launch::line && lines==1 && fault==Problem::echo && arm) *v=0;
        if (a==0x20e00 && *v==0x11df && fault==Problem::clock) *v=0;
        if (a==0x20e58 && arm && drivesStep() &&
            ((fault==Problem::serialOther && !steps) || (fault==Problem::serialSource && steps==1))) *v=0;
        if (a==0x201a0 && arm) {
            *v=!moving()?2:time-readyAt()-edge<5120?3:5;
            if (fault==Problem::early && !polled) *v=3;
            if (fault==Problem::terminal && polled==4) *v=10;
            if (fault==Problem::lateStart && polled==(sender?27u:7u)) *v=5;
            if (fault==Problem::firstState && steps==1) *v=3;
            if (fault==Problem::sourceTerminal && steps==2) *v=10;
            if (*v==5) ++active;
            ++polled;
        }
        if (a==0x2109c && armed) {
            *v=arm?position():frozen;
            if (fault==Problem::stall && active>0) *v=64;
            if (fault==Problem::skew && polled==2) *v=64;
            if (fault==Problem::firstCursor && steps==1) *v=64;
        }
        if (a==0x210a4 && armed) *v=(fault==Problem::event && polled==3) ||
            (fault==Problem::firstEvent && steps==1);
        if (a==0x201f8) {
            const bool on=sourceCommands==3 || (sender && sourceCommands==4);
            if (loadMask) *v=on ? (0xc03^loadMask):0xc03;
            if ((fault==Problem::midLoad && steps==1) ||
                (fault==Problem::load && polled==2) ||
                (fault==Problem::loadReady && on && !armed) ||
                (fault==Problem::loadReturn && sourceCommands==(sender?5u:4u))) *v^=1;
        }
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(cmd==2 && !gone && a!=launch::pfi0 && a!=launch::pfi1 && a!=0x20b1c);
        if (arm && !drivesStep()) assert(a!=0x20e54 && a!=0x20e5c && a!=0x20e60);
        if (drivesStep() && a==0x20e54 && v==0x065a1701) {
            const auto i=(low>>16)&1,code=low&0xffff;
            if (arm) {
                assert(chosen==3 && sourceSet && sourceCommands==4 && thresholdCount==2);
                assert(steps<2 && i==(steps?channel:1-channel) && code==center[i]);
                assert(rising ? code>dac[i]:code<dac[i]);
                dac[i]=code;
                ++commands;
                serial.emplace_back(v,low);
                ++steps;
                return;
            }
            dac[i]=code;
        }
        if (drivesStep() && a==0x20184 && v==1)
            assert(dac[0]!=center[0] && dac[1]!=center[1]);
        if (a==launch::line) {
            constexpr unsigned words[]={0x120,0x20,0};
            assert(sender && lines<3 && v==words[lines]);
            if (!lines) assert(!arm && chosen==3 && reg(launch::input)==0x450148);
            ++lines;
            reg(a)=v;
            return;
        }
        if (a==launch::input && select==4) {
            assert(!arm && v!=0x454100 && v!=0x14000);
            constexpr unsigned normal[][5]={{0x10000,0x10108,0x10008,0x4000,0},
                                            {0x10000,0x10148,0x450148,0x450048,0x4000}};
            if (fault==Problem::none) assert(chosen<(sender?5u:4u) && v==normal[sender][chosen]);
            ++chosen;reg(a)=v;return;
        }
        if (a==trig::rx && v==0x18000) {RecordBus::MemoryWrite32(b,a,v);return;}
        if (a==0x20184 && v==1)
            assert(!armed && sourceSet==sender && chosen==(sender?3u:2u) &&
                   reg(0x20e00)==(sender?0x11dfu:0x10dfu));
        const auto was=arm;
        InputBus::MemoryWrite32(b,a,v);
        if (was && !arm) frozen=position();
    }
    void drain() {
        if (copied==PXIeRingCount(h)) return;
        auto f=PXIeRingRead(h,ctl,id,windows,copied);
        assert(f && PXIeRingCount(h)==copied+1 && f->progress[5]==pair(copied,role));
        assert(f->progress[6]==out.armedAt && f->progress[7]==out.armReturned);
        if (file) assert(fwrite(f,sizeof(*f),1,file)==1);
        assert(PXIeRingAcknowledge(ctl,copied));
        ++copied;
    }
    void delayUS(unsigned us) {
        assert(cmd==2 && us>0 && us<=50000 && !gone);
        time+=us;
        if (fault==Problem::shortDelay && arm && us==2000) time-=500;
        if (us==30000 && drivesStep() && ((arm && ((fault==Problem::shortOther && steps==1) ||
            (fault==Problem::shortSource && steps==2))) ||
            (!armed && fault==Problem::preArmSlip && dac[0]!=center[0] && dac[1]!=center[1]))) time-=5000;
        if (us!=100) return;
        const unsigned turn=PXIeDuoOffer(h);
        if (turn==1 && !PXIeDuoReleased(ctl)) {
            if (time<readyUS) return;
            assert(PXIeDuoRelease(h,ctl,id,1,6250,windows));
            return;
        }
        for (unsigned i=0;i<5;++i) {
            auto ticket=PXIeWaiting(gates+i);
            if (!ticket || PXIeReleased(gates+i)) continue;
            assert(turn==1 && out.granted==1 && !out.launched && !reads);
            const unsigned base=stepMode()?(edge ? edge+26200:102600):(edge ? edge:42600);
            const unsigned plan[][5]={{1800,5200,base+7700,base+10700,0},
                                      {1000,3600,6000,base+9700,base+11600}};
            assert(plan[sender][i]);
            if (time<readyAt()+plan[sender][i]) return;
            if (i==slot) {
                if (fault==Problem::late) return;
                if (fault==Problem::cancel) {PXIeCancel(gates+i);return;}
                if (fault==Problem::invalidTicket) {gates[i].waiting++;return;}
                if (fault==Problem::unexpected) {gates[4].released=1;return;}
            }
            assert(PXIeAnswer(gates+i,ticket));
            return;
        }
        if (turn<2 || PXIeDuoReleased(ctl)==turn) return;
        assert(edge && out.launched && !out.gateQuiet && !out.launchClosed && !reg(launch::line));
        auto start=PXIeDuoStartWords(h,0);
        assert(start[0]==pair(PXIeStampAPI,role) && !start[31] && !PXIeDuoStartWords(h,1)[0]);
        assert((start[29]&0xff000000u)==coupled::stamp);
        if (!schedule.due(time,readyAt()+edge+9500,turn,sender)) return;
        drain();
        if (stop && stop==copied) {PXIeRingStop(ctl);return;}
        assert(PXIeDuoRelease(h,ctl,id,turn,6250,windows));
    }
    void run(const AnalogCal &cal,const analog::Sweep &sweep,unsigned early,FILE *sink) {
        file=sink;stop=early;loadMask=held>>10;
        auto &s=*recording;
        Front<Endpoint,Endpoint> front(this,7,*this,&available);
        constexpr unsigned from=PXIeRingAfterFront;
        assert(front.resolve(&cal,&sweep,held));
        assert(!front.resolveGate(&cal,PXIeLaunchSource));
        assert(front.resolveGate(&cal,role) && !front.resolveGate(&cal,role));
        const auto field=front.key()&65535u;
        assert(choice==PXIeDuoGateChoice(role) && field==PXIeDuoGatePreset(role,PXIeStampAPI) && front.key()>>16==held);
        const unsigned gateMethod=stepMode()?unsigned(PXIeRingDuoStepTwenty):coupled::gate;
        for (unsigned i=0;i<2;++i) center[i]=front.profile.bias[i][analog::center];
        const auto token=stepMode()?0x4c5a0000u|(choice&255):choice>=4096 ? ((choice>>8)<<26)|(field<<8)|(choice&255):
                                      choice | (field==1000 ? 0:field<<8);
        assert(PXIeDuoGateFromRequest(sender,field,token,PXIeStampAPI)==role);
        assert(PXIeDuoGateRequest(role)==token);
        const uint64_t seq=Journal::sequence(from,1)|(held<<16)|(uint64_t(token|coupled::stamp)<<32);
        assert(!book.begin(out,id,gateMethod,seq^(1u<<16),from,true,held,role));
        assert(!book.begin(out,id,gateMethod,seq^(1ull<<40),from,true,held,role));
        assert(PXIeDuoProfileBits(gateMethod)==coupled::stamp);
        assert(!book.begin(out,id,gateMethod,seq^(1ull<<56),from,true,held,role));
        assert(!book.begin(out,id,gateMethod,seq,from,true));
        assert(!book.begin(out,id,gateMethod,seq,from,true,0,PXIeLaunchSource));
        assert(!book.begin(out,id,PXIeRingDuoStartTwenty,seq,from,true,held,role));
        assert(!book.begin(out,id,gateMethod,seq^uint64_t(1)<<32,from,true,held,role));
        assert(book.begin(out,id,gateMethod,seq,from,true,held,role));
        assert(out.startFresh() && !out.completeDuo() && !out.waitExpired());
        if (fault==Problem::wrongRole) out.launchTag=(sender?PXIeRingGateListener:PXIeRingGateSource)|choice;
        if (fault==Problem::staleMode) out.pairedSelector=PXIeRingDuoStartTwenty;
        s.producer=&out;s.finiteSource=from;s.requested=windows;
        auto transfer=[&](RingWave &w) {
            assert(!cmd && arm && armed==1 && active>=4 && edge && !pulses && steps==(drivesStep()?2u:0u));
            if (drivesStep()) assert(dac[0]==center[0] && dac[1]==center[1]);
            assert(!reg(launch::line) && (!sender || lines==3) && !out.gateQuiet);
            assert(out.launched && !out.launchClosed && out.granted==reads+2 && copied==reads);
            const auto absolute=coupled::flow ? PXIeFlowStart(reads):reads*step;
            assert(w.circular==coupled::flow && w.multiTurn==coupled::flow &&
                   w.seek==absolute%PXIeRingStride && w.streamBlock==reads);
            assert(time-readyAt()-edge>=(1152+3840+coupled::pace(reads))*5);
            Window d;
            d.secondBoard=!sender;
            d.initial=d.payloadBytes=PXIeStreamWindowBytes;
            d.stride=PXIeRingStride;
            d.seek=w.seek;
            d.lapBase=absolute-w.seek;
            if (fault==Problem::seam && reads==1) d.shift=true;
            Test tx(&d,7,d,d,w.bus,&w);
            tx.run(true);
            assert(!d.cmd && d.grants==1 && d.issues==1);
            if (fault==Problem::cancelDMA && !reads) PXIeDuoCancel(ctl);
            ++reads;
            time+=850;
        };
        Run task(this,7,*this,s,&available);
        task.front=&front;
        task.run(true,transfer);
        uint64_t result[16]{};
        s.seal(result);
        assert(!cmd && !arm && armed<=1 && !pulses && steps<=(drivesStep()?2u:0u) && !reg(launch::line) && !book.ready());
        assert(!lines || (sender && lines==3));
        if (fault!=Problem::none) {
            if (s.accepted) fprintf(stderr,"accepted fault %u/%u sender=%u\n",unsigned(fault),slot,sender);
            assert(!s.accepted && !s.valid() && PXIeRingState(h)==PXIeRingRejected);
            assert(!book.receipt(out,id,seq));
            if (fault!=Problem::seam && fault!=Problem::cancelDMA && fault!=Problem::badRelease && fault!=Problem::loadReturn) assert(!reads);
            if (fault==Problem::loadReady || fault==Problem::preArmSlip) assert(!armed);
            if (fault==Problem::firstState || fault==Problem::firstCursor || fault==Problem::firstEvent ||
                fault==Problem::serialSource || fault==Problem::shortOther || fault==Problem::midLoad)
                assert(steps==1 && !out.launched);
            if (fault==Problem::serialOther) assert(!steps && !out.launched);
            if (fault==Problem::shortSource || fault==Problem::sourceTerminal)
                assert(steps==2 && !out.launched);
            return;
        }
        auto &r=s.control;
        auto &p=s.startProof;
        if (!s.accepted) {
            fprintf(stderr,"sender%u key%u edge%u clk%x pins%u gates%u step%u err%u at%x front%u err%u W%u serial%u calls%u time%llu ok%u\n",
                sender,choice,edge,reg(0x20e00),p.pins,p.confirmed,unsigned(s.stepAtStop),unsigned(r.error),r.errorAt,
                front.phase,unsigned(front.r.error),front.r.writes,front.serial.writes,front.serial.commands,time,front.ok());
            fprintf(stderr,"R%u W%u delta%u/%u polls%u/%u/%u/%u step%u/%u time%u launched%u %u quiet%u proof%u state%u\n",
                r.reads,r.writes,s.startReads(),s.startWrites(),r.polls,r.idlePolls,r.readyPolls,r.configPolls,
                task.tx.stage,task.rx.stage,r.elapsed,out.launched,out.launchClosed,s.quiet,p.ok(),PXIeRingState(h));
        }
        assert(s.accepted && s.valid() && PXIeRingState(h)==(edge?PXIeRingDone:PXIeRingNoStart));
        assert(front.termination()==(loadMask ? (0x0c030c03^loadMask):0u));
        assert(p.loadMask==loadMask && p.waitStatus==(0xc03^loadMask) && p.runStatus==(0xc03^loadMask));
        assert(front.ok() && reg(0x20e00)==0x10df && p.pulse==0 && p.pulsed==0 && p.expired==!edge);
        if (drivesStep()) {
            assert(front.pairMoves==4 && steps==2 && p.primedUS>=60000 && p.otherUS>30000 && p.checks>=2);
            auto q=p;
            q.primedUS=59999;
            assert(!q.ok());
            q=p;q.otherUS=q.lastWait+30000;
            assert(!q.ok());
            q=p;q.otherUS=q.decision-q.arm-29999;
            assert(!q.ok());
            q=p;q.checks=1;
            assert(!q.ok());
        } else {
            assert(!steps && !p.otherUS && !p.primedUS && !front.pairMoves);
            auto q=p;q.otherUS=32000;
            assert(!q.ok());
        }
        assert(thresholdCount==(sender?4u:0u) && (!sender || edge || p.checks==20));
        drain();
        assert(copied==reads && copied==(edge?(stop?stop:windows):0) && out.highWater==unsigned(edge!=0));
        assert(out.completeDuo() && out.launchClosed && out.granted==copied+1 && book.receipt(out,id,seq));
        assert(!book.receipt(out,id+1,seq) && !book.receipt(out,id,seq^(1ull<<32)));
        auto *a=PXIeDuoStartWords(h,0),*b=PXIeDuoStartWords(h,1);
        for (unsigned j=0;j<32;++j)
            if (j!=25 && j!=31) assert((a[j]|(j==29?64u:0u))==b[j]);
        assert(uint32_t(b[25])==0x3c076 && b[31]>=b[12]+s.points[copied].after);
        for (unsigned j=0;j<2;++j) {
            auto *flags=const_cast<uint64_t *>(PXIeDuoStartWords(h,j))+29;
            assert((*flags&0xff000000u)==coupled::stamp);
            *flags^=1u<<24;
            assert(!book.receipt(out,id,seq));
            *flags^=1u<<24;
            assert(*flags>>48==held);
            *flags^=1ull<<48;
            assert(!book.receipt(out,id,seq));
            *flags^=1ull<<48;
        }
        assert(!book.receipt(out,id,seq^(1ull<<56)));
        out.launchTag=sender ? PXIeRingGateListener|choice:PXIeRingGateSource|choice;
        assert(!s.valid() && !book.receipt(out,id,seq));
        out.launchTag=role;
        out.launchClosed=false;
        assert(!s.valid() && !book.receipt(out,id,seq));
        out.launchClosed=true;
        out.pairedSelector=PXIeRingDuoTwenty;
        assert(!s.valid() && !book.receipt(out,id,seq));
        out.pairedSelector=gateMethod;
        assert(s.valid() && book.receipt(out,id,seq));
        const auto calls=access;
        task.run(true,transfer);
        assert(calls==access && s.accepted);
        if (file) {
            assert(fwrite(h,sizeof(*h),1,file)==1);
            assert(fwrite(a,8,64,file)==64);
            const auto &q=front.profile;
            const uint64_t values[]={front.key(),q.bias[0][analog::center],q.bias[1][analog::center],
                q.cap[0],q.cap[1],front.serial.commands,front.serial.writes,front.armEvidence(),front.r.readyPolls,
                front.serial.spent,front.setupUS,front.releaseUS,front.checks,front.termination()};
            assert(fwrite(values,sizeof values,1,file)==1);
        }
        book.finish(out);
        assert(!book.ready());
    }
};

static analog::Sweep qualify(const AnalogCal &cal,unsigned a,unsigned b) {
    PXIeTomicPreset x{},y{};
    const auto aa=pxieTomicPresetAt(a),bb=pxieTomicPresetAt(b);
    const auto preset=pxieTomicSweepKey(aa,bb,PXIeStampAPI);
    assert(pxieTomicPreset(aa,PXIeStampAPI,&x) && pxieTomicPreset(bb,PXIeStampAPI,&y));
    RangeBus bus(cal,x,y);
    analog::Sweep sweep;
    analog::Qualify<RangeBus,RangeBus>(&bus,7,bus,sweep,&bus.available).run(&cal,preset);
    assert(sweep.ok() && sweep.profile.key()==preset);
    return sweep;
}

static void matrix(const AnalogCal &cal,bool sender,const char *folder) {
    auto path=std::string(folder)+(sender?"/A-grid.bin":"/B-grid.bin");
    auto file=fopen(path.c_str(),"wbx");
    assert(file && fwrite(cal.image,sizeof cal.image,1,file)==1);
    unsigned accepted=0,excluded=0,runs=0;
    for (unsigned a=0;a<30;++a) for (unsigned b=0;b<30;++b) {
        const auto sweep=qualify(cal,a,b);
        const auto &p=sweep.profile;
        const auto preset=p.key();
        InputBus bus(false);
        for (unsigned key=1;key<=68;++key) {
            const unsigned ch=(key-1)&1;
            const auto canonical=PXIeDuoGateTag(sender,preset,key,PXIeStampAPI);
            assert(PXIeDuoGateTag(sender,preset,key,PXIeDuoFrontAPI-1)==(preset==1000 ? canonical:0));
            assert(!PXIeDuoGatePreset((sender ? PXIeDuoGateA:PXIeDuoGateB)|(1000u<<8)|key,PXIeStampAPI));
            assert(!PXIeDuoGatePreset((uint64_t(1)<<32)|canonical,PXIeStampAPI));
            Front<InputBus,InputBus> front(&bus,7,bus,&bus.available);
            assert(front.resolve(&cal,&sweep));
            const auto mismatch=PXIeDuoGateTag(sender,preset==1000 ? 2000:1000,33,PXIeStampAPI);
            assert(mismatch && !front.resolveGate(&cal,mismatch));
            assert(!front.resolveGate(&cal,PXIeDuoGateTag(sender,preset,69,PXIeStampAPI)));
            const bool ok=front.resolveGate(&cal,canonical);
            assert(!bus.access && !front.tag && front.key()==preset && ok==bool(canonical));
            if (ok) {
                assert(PXIeDuoGateChoice(canonical)==key && PXIeDuoGatePreset(canonical,PXIeStampAPI)==preset);
                assert(bool(PXIeDuoSource(canonical))==sender && !PXIeRingWaitChoice(canonical) &&
                       !PXIeRingStepChoice(canonical) && !PXIeDuoStartTag(canonical));
                assert(front.channel==ch && front.rising==(((key-1)&2u)==0));
                ++accepted;
            } else ++excluded;
            for (unsigned i=0;i<2;++i) {
                if (sender && ok && i==ch) continue;
                assert(p.low[i]==front.profile.low[i] && p.high[i]==front.profile.high[i]);
            }
            const uint32_t record[]={preset,key,canonical,PXIeDuoGateRequest(canonical),
                 ok && sender ? front.profile.low[ch]:0,ok && sender ? front.profile.high[ch]:0,
                 p.bias[0][analog::center],p.bias[1][analog::center],p.cap[0],p.cap[1]};
            assert(fwrite(record,sizeof record,1,file)==1);
        }
        if (a==b || b==(a+11)%30) {
            for (unsigned at:{0u,9500u}) {
                auto card=std::make_unique<Endpoint>(sender,preset,33+2*(a&1)+unsigned(a!=b),at);
                card->run(cal,sweep,3,nullptr);
                ++runs;
            }
        }
    }
    assert(fclose(file)==0 && accepted+excluded==61200 && runs==120);
    printf("Grid %c: %u calibrated roles, %u excluded, %u active or expired streams\n",
           sender?'A':'B',accepted,excluded,runs);
}

// Exercise the relative level grid on every source preset and channel.
// Pair it with a different range and band. Also cover every other pair at
// both extremes and zero. Verify from the serialized table in Python.
static void relativeMatrix(const AnalogCal &cal,bool sender,const char *folder) {
    auto path=std::string(folder)+(sender?"/A-relative.bin":"/B-relative.bin");
    auto file=fopen(path.c_str(),"wbx");
    assert(file && fwrite(cal.image,sizeof cal.image,1,file)==1);
    unsigned accepted=0,excluded=0,runs=0;
    assert(!PXIeDuoRelativeKey(2,0,0,0) && !PXIeDuoRelativeKey(0,2,0,0));
    assert(!PXIeDuoRelativeKey(1,0,-101,1) && !PXIeDuoRelativeKey(0,1,101,2) && !PXIeDuoRelativeKey(0,1,0,4));
    for (unsigned a=0;a<30;++a) for (unsigned b=0;b<30;++b) {
        const auto sweep=qualify(cal,a,b);
        const auto &p=sweep.profile;
        const auto preset=p.key();
        InputBus bus(false);
        const bool all=b==(a+11)%30;
        for (unsigned k=0;k<4096;++k) {
            const unsigned ch=k&1,rise=!(k&2),w=k>>10;
            const int n=int((k>>2)&255)-100;
            if (!all && n!=-100 && n!=0 && n!=100) continue;
            const unsigned key=4096+k;
            const bool legal=n<=100 && std::abs(n+(rise?-1:1)*(w==3?40:w==2?20:w==1?4:10))<=110;
            assert(PXIeDuoRelativeKey(ch,rise,n,w)==(n>100 ? 0:key));
            const auto tag=PXIeDuoGateTag(sender,preset,key,PXIeStampAPI);
            assert(!PXIeDuoGateTag(sender,preset,key,PXIeDuoRelativeAPI-1));
            const auto marker=((sender ? 1u:2u)<<28)|(preset<<12)|k;
            assert(tag==(legal ? marker:0));
            assert(!PXIeDuoGatePreset(marker,PXIeDuoRelativeAPI-1));
            assert(!PXIeDuoGatePreset((uint64_t(1)<<32)|marker,PXIeStampAPI));
            assert(PXIeDuoGatePreset(marker,PXIeStampAPI)==(legal?preset:0));
            assert(!PXIeRingWaitChoice(marker) && !PXIeRingStepChoice(marker) && !PXIeDuoStartTag(marker));
            const unsigned word=(key>>8<<26)|(preset<<8)|(k&255);
            assert(PXIeDuoGateFromRequest(sender,preset,word,PXIeStampAPI)==tag);
            assert(PXIeDuoGateRequest(marker)==(legal?word:0));
            for (unsigned bit:{8u,24u,25u,31u})
                assert(!PXIeDuoGateFromRequest(sender,preset,word^(1u<<bit),PXIeStampAPI));
            Front<InputBus,InputBus> front(&bus,7,bus,&bus.available);
            assert(front.resolve(&cal,&sweep));
            const bool ok=front.resolveGate(&cal,marker);
            assert(!bus.access && !front.tag && front.key()==preset && ok==legal);
            if (ok) {
                assert(PXIeDuoGateChoice(marker)==key && bool(PXIeDuoSource(marker))==sender);
                assert(front.channel==ch && front.rising==rise);
                ++accepted;
            } else ++excluded;
            for (unsigned i=0;i<2;++i) {
                if (sender && ok && i==ch) continue;
                assert(p.low[i]==front.profile.low[i] && p.high[i]==front.profile.high[i]);
            }
            const uint32_t record[]={preset,key,tag,PXIeDuoGateRequest(tag),
                 ok && sender ? front.profile.low[ch]:0,ok && sender ? front.profile.high[ch]:0,
                 p.bias[0][analog::center],p.bias[1][analog::center],p.cap[0],p.cap[1]};
            assert(fwrite(record,sizeof record,1,file)==1);
        }
        if (all || a==b) {
            for (unsigned at:{0u,9500u}) {
                auto card=std::make_unique<Endpoint>(sender,preset,PXIeDuoRelativeKey(a&1,(a>>1)&1,int(a)*4-58,a/8),at);
                card->run(cal,sweep,3,nullptr);
                ++runs;
            }
        }
    }
    assert(fclose(file)==0 && accepted+excluded==30*4096+870*48 && runs==120);
    printf("Relative grid %c: %u accepted, %u excluded, %u active or expired streams\n",
           sender?'A':'B',accepted,excluded,runs);
}

// Full front-end and comparator validation runs before any PCI access.
// At each position test both directions and the absolute and moving limits.
static void heldMatrix(const AnalogCal &cal,bool sender,const char *folder) {
    const auto path=std::string(folder)+(sender?"/A-held.bin":"/B-held.bin");
    auto file=fopen(path.c_str(),"wbx");
    assert(file && fwrite(cal.image,sizeof cal.image,1,file)==1);
    unsigned accepted=0,excluded=0,runs=0;
    for (unsigned a=0;a<30;++a) {
        const auto sweep=qualify(cal,a,(a+11)%30);
        const auto preset=sweep.profile.key();
        InputBus bus(false);
        for (int x=-4;x<=4;++x) for (int y=-4;y<=4;++y) for (unsigned ac=0;ac<4;++ac) {
            const unsigned frontKey=pxieTomicRingKey(preset,x,y,ac,0),held=frontKey>>16;
            assert(frontKey && !PXIeDuoGatePositions(0,held,PXIeStampAPI));
            for (unsigned i=0;i<4;++i) for (int n:{-100,-70,-1,0,1,70,100}) {
                const unsigned rise=!(i&2u),ch=i&1u,pos=ch ? y+4:x+4;
                const unsigned width=std::abs(n)==70 ? 3:std::abs(n)==1 ? 2:n==0 ? 1:0;
                const unsigned key=PXIeDuoRelativeKey(ch,rise,n,width);
                const unsigned role=PXIeDuoGateTag(sender,preset,key,PXIeStampAPI);
                assert(role);
                const int level=n*2,relative=level-25*(int(pos)-4);
                const int reset=(rise?-1:1)*(width==3?80:width==2?40:width==1?8:20);
                const bool legal=!sender || (std::abs(relative)<=200 && std::abs(relative+reset)<=220);
                assert(bool(PXIeDuoGatePositions(role,held,PXIeStampAPI))==legal);
                assert(bool(PXIeDuoGatePositions(role,held,PXIeDuoHeldAPI-1))==!held);
                assert(!PXIeDuoGatePositions(role,held|1024u,PXIeDuoLoadAPI-1));
                assert(!PXIeDuoGatePositions(role,168u,PXIeStampAPI));
                Front<InputBus,InputBus> front(&bus,7,bus,&bus.available);
                assert(front.resolve(&cal,&sweep,held));
                if (held) assert(!front.resolveGate(&cal,PXIeDuoGateTag(sender,preset,33,PXIeStampAPI)));
                const bool ok=front.resolveGate(&cal,role);
                assert(!bus.access && front.key()==frontKey && ok==legal);
                if (ok) ++accepted;else ++excluded;
                const auto &p=front.profile;
                const uint32_t row[]={frontKey,key,role,PXIeDuoGateRequest(role),
                     ok && sender ? p.low[ch]:0,ok && sender ? p.high[ch]:0,
                     p.bias[0][analog::center],p.bias[1][analog::center],p.cap[0],p.cap[1]};
                assert(fwrite(row,sizeof row,1,file)==1);
            }
        }
        for (unsigned ac=0;ac<4;++ac) {
            const auto held=pxieTomicRingKey(preset,-4,4,ac,0)>>16;
            auto card=std::make_unique<Endpoint>(sender,preset,PXIeDuoRelativeKey(a&1,(a>>1)&1,0,ac),a&1?0:9500);
            card->held=held;
            card->run(cal,sweep,3,nullptr);
            ++runs;
        }
    }
    assert(fclose(file)==0 && accepted+excluded==30*81*4*4*7 && runs==120);
    printf("Held %c: %u accepted, %u rejected, %u starts or expiries\n",sender?'A':'B',accepted,excluded,runs);
}

// Each member uses its own range. Reject an illegal termination before
// touching PCI even if only the passive listener would be affected.
static void loadedMatrix(const AnalogCal &cal,bool sender,const char *folder) {
    const auto path=std::string(folder)+(sender?"/A-loaded.bin":"/B-loaded.bin");
    auto file=fopen(path.c_str(),"wbx");
    assert(file && fwrite(cal.image,sizeof cal.image,1,file)==1);
    unsigned accepted=0,excluded=0,limited=0,runs=0;
    constexpr int pairs[][2]={{0,0},{4,-3},{-2,4}};
    for (unsigned a=0;a<30;++a) for (unsigned b=0;b<30;++b) {
        const auto sweep=qualify(cal,a,b);
        const auto preset=sweep.profile.key();
        PXIeTomicPreset cfg[2]{};
        for (unsigned i=0;i<2;++i) assert(pxieTomicPairMember(preset,PXIeStampAPI,i,&cfg[i]));
        InputBus bus(false);
        for (auto &pos:pairs) for (unsigned ac=0;ac<4;++ac) for (unsigned term=0;term<4;++term) {
            bool valid=true;
            for (unsigned i=0;i<2;++i) if ((term>>i)&1)
                valid&=cfg[i].rangeMV<5000 || (cfg[i].rangeMV==5000 && pos[i]==0);
            const unsigned base=pxieTomicRingKey(preset,pos[0],pos[1],ac,0);
            const unsigned f=base|(term<<26),held=f>>16;
            assert(base && pxieTomicRingKey(preset,pos[0],pos[1],ac,term)==(valid?f:0));
            for (unsigned i=0;i<4;++i) {
                const unsigned rise=!(i&2),ch=i&1;
                const int step=rise?70:-70;
                const unsigned key=PXIeDuoRelativeKey(ch,rise,step,3);
                const unsigned role=PXIeDuoGateTag(sender,preset,key,PXIeStampAPI);
                const bool legal=valid && (!sender || std::abs(2*step-25*pos[ch])<=200);
                assert(role && bool(PXIeDuoGatePositions(role,held,PXIeStampAPI))==legal);
                assert(bool(PXIeDuoGatePositions(role,held,PXIeDuoLoadAPI-1))==(legal && !term));
                assert(!PXIeDuoGatePositions(role,held|4096u,PXIeStampAPI));
                Front<InputBus,InputBus> front(&bus,7,bus,&bus.available);
                assert(front.resolve(&cal,&sweep,held)==valid);
                assert(front.resolveGate(&cal,role)==legal && !bus.access && !bus.cmd);
                const auto &p=front.profile;
                if (valid) assert(p.loadMask==term && p.acMask==ac && front.key()==f);
                if (!valid) ++excluded;else if (legal) ++accepted;else ++limited;
                const uint32_t row[]={f,key,role,PXIeDuoGateRequest(role),
                    legal && sender?p.low[ch]:0,legal && sender?p.high[ch]:0,
                    valid?p.bias[0][analog::center]:0,valid?p.bias[1][analog::center]:0,
                    valid?p.cap[0]:0,valid?p.cap[1]:0};
                assert(fwrite(row,sizeof row,1,file)==1);
            }
            if (valid && term && a==b && !pos[0]) {
                auto card=std::make_unique<Endpoint>(sender,preset,
                    PXIeDuoRelativeKey(ac&1,(ac>>1)&1,0,ac),(a+term+ac)&1?0:9500);
                card->held=held;
                card->run(cal,sweep,3,nullptr);
                ++runs;
            }
        }
    }
    assert(fclose(file)==0 && accepted+excluded+limited==900*3*4*4*4 && runs);
    printf("Loaded %c: %u accepted, %u outside load, %u outside trigger, %u starts or expiries\n",
           sender?'A':'B',accepted,excluded,limited,runs);
}

int main(int argc,char **argv) {
    const bool loadedGrid=argc==3 && (!strcmp(argv[2],"--loaded-grid") || !strcmp(argv[2],"--numeric-loaded-grid"));
    const bool loadedMode=argc==3 && (!strcmp(argv[2],"--loaded") || !strcmp(argv[2],"--numeric-loaded"));
    const bool heldGrid=argc==3 && (!strcmp(argv[2],"--held-grid") || !strcmp(argv[2],"--numeric-held-grid"));
    const bool heldMode=loadedMode || (argc==3 && (!strcmp(argv[2],"--held") || !strcmp(argv[2],"--numeric-held")));
    const bool relativeGrid=argc==3 && (!strcmp(argv[2],"--level-grid") || !strcmp(argv[2],"--numeric-level-grid"));
    const bool relative=heldMode || (argc==3 && (!strcmp(argv[2],"--level") || !strcmp(argv[2],"--numeric-level")));
    const bool stepped=argc==3 && (!strcmp(argv[2],"--step") || !strcmp(argv[2],"--numeric-step"));
    const bool numeric=argc==3 && (!strcmp(argv[2],"--numeric-step") || !strcmp(argv[2],"--numeric-loaded") || !strcmp(argv[2],"--numeric-held") || !strcmp(argv[2],"--numeric-level") || !strcmp(argv[2],"--numeric") || !strcmp(argv[2],"--numeric-split"));
    const bool width=argc==3 && !strcmp(argv[2],"--width");
    const bool split=relative || width || (argc==3 && (!strcmp(argv[2],"--split") || !strcmp(argv[2],"--numeric-split")));
    const bool grid=loadedGrid || heldGrid || relativeGrid || (argc==3 && (!strcmp(argv[2],"--grid") || !strcmp(argv[2],"--numeric-grid")));
    const bool realGrid=grid && (!strcmp(argv[2],"--numeric-loaded-grid") || !strcmp(argv[2],"--numeric-held-grid") || !strcmp(argv[2],"--numeric-grid") || !strcmp(argv[2],"--numeric-level-grid"));
    assert(argc<=2 || numeric || split || grid || (stepped && !coupled::flow));
    unsigned failed=0,passed=0;
    for (bool sender:{true,false}) {
        auto cal=fixture();
        if (numeric || realGrid) {
            assert(fread(cal.image,1,sizeof cal.image,stdin)==sizeof cal.image);
            resealModel(cal);
        }
        else if (loadedMode || loadedGrid) cal=terminatedBands(withBands(cal));
        else if (split || grid) cal=withBands(cal);
        cal.elapsed=7011;
        if (grid) {(loadedGrid ? loadedMatrix:heldGrid ? heldMatrix:relativeGrid ? relativeMatrix:matrix)(cal,sender,argv[1]);continue;}
        auto chip=std::make_unique<Chip>();
        const auto proof=exercise(*chip,cal,true);
        const auto sweep=width ? qualify(cal,sender ? 25:12,sender ? 5:25):
            split ? qualify(cal,sender ? 20:17,sender ? 19:1):frontCheck(cal,1000,20);
        if (argc>=2) {
            const uint64_t id=sender?0x721:0x722;
            const auto name=std::string(argv[1])+(sender?"/A-setup.bin":"/B-setup.bin");
            auto file=fopen(name.c_str(),"wbx");
            assert(file);
            uint64_t raw[16]{};
            cal.encode(raw,id);
            assert(fwrite(raw,sizeof raw,1,file)==1 && fwrite(cal.image,sizeof cal.image,1,file)==1);
            proof.encode(raw,id);
            assert(fwrite(raw,sizeof raw,1,file)==1);
            sweep.encode(raw,id);
            assert(fwrite(raw,sizeof raw,1,file)==1);
            for (const auto &f:sweep.frame) assert(fwrite(f.raw,sizeof f.raw,1,file)==1);
            assert(!fclose(file));
        }
        const auto preset=sweep.profile.key();
        const auto held=!heldMode ? 0 : (sender ? pxieTomicRingKey(preset,-2,0,1,loadedMode?1:0):pxieTomicRingKey(preset,4,-3,2,loadedMode?2:0))>>16;
        assert(bool(held)==heldMode);
        auto exercise=[&](unsigned key,unsigned edge,unsigned count,Problem fault,unsigned slot=0,const char *name=nullptr) {
            auto card=std::make_unique<Endpoint>(sender,sweep.profile.key(),key,edge,fault,slot);
            card->held=held;
            FILE *file=nullptr;
            if (name && argc>=2) {
                std::string path=std::string(argv[1])+"/"+(sender?"A":"B")+"-"+name+".bin";
                file=fopen(path.c_str(),"wbx");
                assert(file);
            }
            card->run(cal,sweep,count,file);
            if (file) assert(fclose(file)==0);
            fault==Problem::none ? ++passed:++failed;
        };
        if (stepped) {
            assert(!coupled::flow && preset==1000 && !held);
            constexpr unsigned step0=0x2001u;
            for (unsigned key:{1u,2u,67u,68u}) {
                const unsigned token=key|0x2000u;
                const auto role=PXIeDuoGateTag(sender,1000,token,PXIeStampAPI);
                const auto normal=PXIeDuoGateTag(sender,1000,key,PXIeStampAPI);
                assert(role==((sender?0x5160bc00u:0x5160bd00u)|key));
                assert(!PXIeDuoGateTag(sender,1000,token,PXIeDuoStepAPI-1));
                assert(!PXIeDuoGateTag(sender,2000,token,PXIeStampAPI));
                assert(!PXIeDuoGatePositions(role,0x100,PXIeStampAPI));
                assert(!PXIeDuoGateMatches(PXIeRingDuoGateTwenty,role));
                assert(!PXIeDuoGateMatches(PXIeRingDuoStepTwenty,normal));
                assert(!PXIeDuoGateMatches(PXIeRingDuoGate150,role));
                assert(!PXIeDuoGateMatches(PXIeRingDuoGate900,role));
                exercise(token,39000,3,Problem::none);
                exercise(token,0,0,Problem::none);
            }
            exercise(step0,39000,3,Problem::none,0,"short");
            exercise(step0,0,0,Problem::none,0,"quiet");
            exercise(0x2044,39000,0,Problem::none,0,"full");
            for (auto issue:{Problem::cancel,Problem::late,Problem::invalidTicket,Problem::unexpected})
                for (unsigned i=0;i<(sender?5u:4u);++i) exercise(step0,39000,3,issue,i);
            for (auto issue:{Problem::staleMode,Problem::wrongRole,Problem::early,Problem::stall,
                             Problem::load,Problem::route,Problem::badRelease,Problem::terminal,Problem::skew,
                             Problem::event,Problem::pin,Problem::seam,Problem::cancelDMA})
                exercise(step0,39000,3,issue);
            exercise(step0,0,0,Problem::lateStart);
            if (sender) for (auto issue:{Problem::clock,Problem::echo,Problem::shortDelay,
                                         Problem::firstState,Problem::firstCursor,Problem::firstEvent,
                                         Problem::serialOther,Problem::serialSource,Problem::shortOther,
                                         Problem::shortSource,Problem::preArmSlip,Problem::midLoad,
                                         Problem::sourceTerminal})
                for (unsigned key:{step0,0x2044u}) exercise(key,39000,3,issue);
            continue;
        }
        const unsigned first=relative?PXIeDuoRelativeKey(0,1,1,1):33;
        const unsigned idle=relative?PXIeDuoRelativeKey(1,0,90,2):68;
        const unsigned last=relative?PXIeDuoRelativeKey(1,1,-70,3):2;
        exercise(first,9500,3,Problem::none,0,"short");
        exercise(idle,0,0,Problem::none,0,"quiet");
        if constexpr (coupled::save!=0) exercise(last,44800,0,Problem::none);
        exercise(last,44800,coupled::save,Problem::none,0,"full");
        for (auto issue:{Problem::cancel,Problem::late,Problem::invalidTicket,Problem::unexpected})
            for (unsigned i=0;i<(sender?5u:4u);++i) exercise(first,9500,3,issue,i);
        for (auto issue:{Problem::staleMode,Problem::wrongRole,Problem::early,Problem::stall,
                         Problem::load,Problem::route,Problem::badRelease,Problem::terminal,Problem::skew,
                         Problem::event,Problem::pin,Problem::seam,Problem::cancelDMA})
            exercise(first,9500,3,issue);
        exercise(first,0,0,Problem::lateStart);
        if (sender) for (auto issue:{Problem::clock,Problem::echo,Problem::shortDelay})
            exercise(first,9500,3,issue);
        if (loadedMode) {
            exercise(first,9500,3,Problem::loadReady);
            exercise(first,9500,3,Problem::loadReturn);
            exercise(idle,0,0,Problem::loadReturn);
        }
        if (relative) {
            for (int step=-100;step<=100;++step) for(unsigned flags=0;flags<16;++flags) {
                const unsigned key=PXIeDuoRelativeKey(flags&1,(flags>>1)&1,step,flags>>2);
                if (PXIeDuoGatePositions(PXIeDuoGateTag(sender,preset,key,PXIeStampAPI),held,PXIeStampAPI))
                    exercise(key,step%3==0 ? 0:step%3==1 ? 9500:44800,2,Problem::none);
            }
        } else for (unsigned key=1;key<=68;++key) if (PXIeDuoGateTag(sender,sweep.profile.key(),key,PXIeStampAPI))
            for (unsigned at:{0u,9500u,44800u}) exercise(key,at,2,Problem::none);
    }
    assert(!(numeric || realGrid) || fgetc(stdin)==EOF);
    if (grid) return 0;
    printf("Dual gated START: %u trials, %u faults, %u+3 windows per side and no DMA on silence\n",passed,failed,windows);
}
