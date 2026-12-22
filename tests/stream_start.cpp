#include "stream_preset_bus.hpp"
#include <cstring>
#include <string>
#include "shared_profile.hpp"

namespace start=topaz::launch;
namespace stream=topaz::stream;
using namespace topaz::stream;

enum class Scenario { good,withdraw,late,stale,earlyMotion,noEdge,activePFI,wrongCount,stuckLine,
             overlapScenario,cancelDuringDMA,wrongRole,invalidMode,badSelect,badRelease,terminal,stall,badCold,badSetup,
             changedSelection,lostSelection,wrongSelector,notReleased };
constexpr uint64_t rendezvous=10120000;
constexpr unsigned method=coupled::pulse,windowCount=coupled::count;

struct Endpoint:PresetBus {
    std::unique_ptr<uint64_t[]> payload=std::make_unique<uint64_t[]>(PXIeRingBytes/8);
    std::unique_ptr<uint64_t[]> requests=std::make_unique<uint64_t[]>(PXIeRingPage/8);
    PXIeRingHeader *h=reinterpret_cast<PXIeRingHeader *>(payload.get());
    PXIeRingControl *ctl=reinterpret_cast<PXIeRingControl *>(requests.get());
    PXIeBarrier *gates=PXIeDuoStartGates(ctl);
    Producer out{h,ctl};
    Journal log{};
    using State=Series<true,5000,coupled::flow,coupled::flow>;
    coupled::Slot schedule{};
    std::unique_ptr<State> recording=std::make_unique<State>();
    const bool sender,conditioned;
    const uint64_t id;
    const uint32_t role;
    unsigned copies=0,frozen=0,clocked=0,drive=0,selectWrites=0,stop=0;
    unsigned active=0,gateScenario=0,statusReads=0,selectionReads=0;
    uint64_t arrival=0;
    FILE *file=nullptr;
    Scenario fault=Scenario::good;

    Endpoint(bool first,bool useFront,Scenario code,unsigned gate):
        sender(first),conditioned(useFront),id(first?0x721:0x722),
        role(first?PXIeLaunchSource:PXIeLaunchListener),gateScenario(gate),fault(code) {
        streamPeriodNS=5000;
        ringMode=true;
        time=conditioned?10000000:10100000;
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        if (conditioned && !(a==start::pfi0 && out.granted && !out.launchClosed)) {
            PresetBus::MemoryRead32(b,a,v);
        } else Controller::MemoryRead32(b,a,v);
        if (*v==UINT32_MAX) return;
        if (a==start::input) {
            if (!selectWrites) {
                assert(statusReads<2 && !armed && !drive && !clocked && cmd==2);
                *v=!statusReads ? (fault==Scenario::badCold ? 0x3c076u:2u):
                    (fault==Scenario::badSetup ? 0x3c077u:conditioned ? 0x3c076u:0x4000u);
                ++statusReads;
            } else if (selectWrites==(sender?3u:2u)) {
                ++selectionReads;
                assert(!armed && !drive && !clocked && cmd==2 && selectionReads<=2);
                // Reproduce the observations of both v277 receivers. The
                // same flag on B, or on A after setup 0x4000, must fail.
                *v=conditioned ? (sender ? 0x2003u:0x3c077u):3;
                if (fault==Scenario::badSelect) *v=9;
                if (fault==Scenario::wrongSelector) *v=0x2003;
                if (fault==Scenario::changedSelection && selectionReads==2) *v=0x3c076;
                if (fault==Scenario::lostSelection && selectionReads==2) *v=UINT32_MAX;
            } else *v=fault==Scenario::notReleased ? 2:0x3c076;
            if (!arm && armed && fault==Scenario::badRelease) *v=9;
        }
        if (a==start::pfi1 && fault==Scenario::activePFI && arm) *v=1;
        if (a==start::line && drive==3 && fault==Scenario::stuckLine) *v=0x120;
        if (arm && a==0x201a0) {
            *v=!arrival ? 2:time-arrival<5120 ? 3:5;
            if (fault==Scenario::earlyMotion && !arrival) *v=3;
            if (fault==Scenario::noEdge && arrival) *v=2;
            if (fault==Scenario::terminal && arrival) *v=10;
            if (*v==5) ++active;
        }
        if (arm && a==0x210a4 && arrival && fault==Scenario::wrongCount) *v=1;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(cmd==2 && a!=start::pfi0 && a!=start::pfi1);
        if (a==start::line) {
            constexpr unsigned expected[]={0x120,0x20,0};
            assert(sender && drive<3 && v==expected[drive]);
            ++drive;
            reg(a)=v;
            ++writes;
            return;
        }
        if (a==start::input && select==4) {
            if (v==0x454100) {
                assert(sender && drive==1 && arm && armed==1 && !clocked && !latched);
                ++clocked;
                arrival=time;
            }
            if (!sender) assert(v!=0x454100 && v!=0x458100);
            reg(a)=v;
            ++selectWrites;
            ++writes;
            return;
        }
        const bool wasArmed=arm;
        if (conditioned) PresetBus::MemoryWrite32(b,a,v);
        else Controller::MemoryWrite32(b,a,v);
        auto position=[&]() -> uint32_t {return !arrival ? 0:64+uint32_t((time-arrival)*8/5&~63ull);};
        if (wasArmed && !arm) frozen=position();
        if (a==0x21098 && v==1 && armed) {
            reg(0x2109c)=arm ? position():frozen;
            if (fault==Scenario::stall && arm && active>=2) reg(0x2109c)=64;
        }
    }
    void drain() {
        if (copies==PXIeRingCount(h)) return;
        const auto *f=PXIeRingRead(h,ctl,id,windowCount,copies);
        assert(copies+1==PXIeRingCount(h) && f);
        assert(f->progress[5]==pair(copies,role) && f->progress[6]==out.armedAt && f->progress[7]==out.armReturned);
        if (file) assert(std::fwrite(f,sizeof(*f),1,file)==1);
        assert(PXIeRingAcknowledge(ctl,copies));
        ++copies;
    }
    void delayUS(unsigned us) {
        if (conditioned) PresetBus::delayUS(us);
        else Controller::delayUS(us);
        if (us!=100) return;
        assert(cmd==2);
        unsigned turn=PXIeDuoOffer(h);
        if (turn==1 && !PXIeDuoReleased(ctl)) {
            if (time<rendezvous) return;
            assert(PXIeDuoRelease(h,ctl,id,1,6250,windowCount));
            return;
        }
        for (unsigned i=0;i<5;++i) {
            const uint64_t ticket=PXIeWaiting(gates+i);
            if (!ticket || PXIeReleased(gates+i)) continue;
            assert(turn==1 && out.granted==1 && !out.launched && !reads);
            constexpr unsigned plan[][5]={{2700,6000,14500,0,0},{500,5000,6200,13000,14500}};
            assert(plan[sender][i]);
            if (time<rendezvous+plan[sender][i]) return;
            if (gateScenario==i) {
                if (fault==Scenario::withdraw) {PXIeCancel(gates+i);return;}
                if (fault==Scenario::late) return;
                if (fault==Scenario::stale) {gates[i].waiting++;return;}
            }
            if (!sender && i==1) arrival=rendezvous+5100;
            assert(PXIeAnswer(gates+i,ticket));
            return;
        }
        if (turn<2 || PXIeDuoReleased(ctl)==turn) return;
        assert(out.launched && !out.launchClosed && !reg(start::line));
        const auto *live=PXIeDuoStartWords(h,0);
        assert(live[0]==pair(PXIeStampAPI,role) && live[1]==id && live[12]==out.armedAt &&
               live[13]==out.armReturned && uint32_t(live[25])==UINT32_MAX && live[31]==0);
        assert(!PXIeDuoStartWords(h,1)[0]);
        // Establish disjoint 850 us transfer slots at the virtual host.
        assert((live[29]&0xff000000u)==coupled::stamp);
        if (!schedule.due(time,rendezvous+7000,turn,sender)) return;
        drain();
        if (stop && stop==copies) {PXIeRingStop(ctl);return;}
        assert(PXIeDuoRelease(h,ctl,id,turn,6250,windowCount));
    }
    void run(unsigned early,FILE *sink) {
        file=sink;
        stop=early;
        auto &s=*recording;
        Front<Endpoint,Endpoint> front(this,7,*this,&available);
        const unsigned from=conditioned ? PXIeRingAfterFront:0;
        if (conditioned) {
            auto cal=withBands(tableFixture());
            auto sweep=frontCheck(cal,10000,20);
            serial.spanMV=10000;
            serial.bandMHz=20;
            assert(front.resolve(&cal,&sweep,0));
        }
        const auto seq=Journal::sequence(from,1)|(uint64_t(coupled::stamp)<<32);
        assert(PXIeDuoProfileBits(method)==coupled::stamp);
        assert(!log.begin(out,id,method,seq^(1ull<<56),from,conditioned,0,role));
        assert(!log.begin(out,id,method,seq,from,conditioned));
        assert(!log.begin(out,id,method,seq,from,conditioned,0,42));
        assert(!log.begin(out,id,PXIeRingDuoTwenty,seq,from,conditioned,0,role));
        assert(log.begin(out,id,method,seq,from,conditioned,0,role));
        assert(out.startFresh() && !out.completeDuo());
        if (fault==Scenario::wrongRole) out.launchTag=0;
        if (fault==Scenario::invalidMode) out.pairedSelector=PXIeRingDuoTwenty;
        s.producer=&out;
        s.finiteSource=from;
        s.requested=windowCount;
        auto transfer=[&](RingWave &w) {
            assert(!cmd && arm && armed==1 && active>=4 && clocked==unsigned(sender));
            assert(!reg(start::line) && (!sender || drive==3));
            assert(out.launched && !out.launchClosed && out.granted==reads+2 && copies==reads);
            const auto absolute=coupled::flow ? PXIeFlowStart(reads):reads*step;
            assert(w.circular==coupled::flow && w.multiTurn==coupled::flow &&
                   w.seek==absolute%PXIeRingStride && w.streamBlock==reads);
            assert(time-arrival>=(1152+3840+coupled::pace(reads))*5);
            Window d;
            d.secondBoard=!sender;
            d.initial=d.payloadBytes=PXIeStreamWindowBytes;
            d.stride=PXIeRingStride;
            d.seek=w.seek;
            d.lapBase=absolute-w.seek;
            if (fault==Scenario::overlapScenario && reads==1) d.shift=true;
            Test check(&d,7,d,d,w.bus,&w);
            check.run(true);
            assert(!d.cmd && d.grants==1 && d.issues==1);
            if (fault==Scenario::cancelDuringDMA && !reads) PXIeDuoCancel(ctl);
            ++reads;
            time+=850;
        };
        Run task(this,7,*this,s,&available);
        if (conditioned) task.front=&front;
        task.run(true,transfer);
        uint64_t result[16]{};
        s.seal(result);
        assert(!cmd && !arm && armed<=1 && !pulses && !reg(start::line) && !log.ready());
        assert(clocked<=unsigned(sender) && (!drive || (sender && drive==3)));
        if (fault!=Scenario::good) {
            if (fault==Scenario::badCold || fault==Scenario::badSetup) {
                assert(statusReads==(fault==Scenario::badCold?1u:2u));
                assert(!drive && !armed && !clocked && !selectWrites && !reads);
            }
            if (fault==Scenario::changedSelection || fault==Scenario::lostSelection ||
                fault==Scenario::wrongSelector) {
                assert(selectionReads==(fault==Scenario::wrongSelector?1u:2u));
                assert(!drive && !armed && !clocked && !reads && !out.launched);
            }
            if (s.accepted) fprintf(stderr,"accepted fault %u\n",unsigned(fault));
            assert(!s.accepted && !s.valid() && PXIeRingState(h)==PXIeRingRejected);
            assert(!log.receipt(out,id,seq));
            if (fault!=Scenario::overlapScenario && fault!=Scenario::cancelDuringDMA && fault!=Scenario::badRelease &&
                fault!=Scenario::notReleased) assert(!reads);
            return;
        }
        assert(statusReads==2 && selectionReads==2 && s.startProof.before==2 &&
               s.startProof.streamEcho==s.startProof.selected &&
               s.startProof.setupWord()==(conditioned?(sender?0x66002003u:0x6603c077u):0x64000003u));
        if (!s.accepted) {
            auto &v=s.control;
            const auto &p=s.startProof;
            fprintf(stderr,"start: drive%u pins%u holds%u ticket %llu/%llu released%llu at %llu front%u\n",
                drive,p.pins,p.confirmed,p.gates[0].offer,p.gates[0].ack,PXIeReleased(gates),time,conditioned);
            fprintf(stderr,"failed %x %u %u stage %u off %x reads %u polls %u %u %u %u "
                "writes %u start %u/%u step %u %u/%u tag %u/%u flags %x\n",
                role,unsigned(v.error),unsigned(v.failedAt),unsigned(v.stage),v.errorAt,
                v.reads,v.polls,v.idlePolls,v.readyPolls,v.configPolls,v.writes,
                unsigned(task.tx.stage),unsigned(task.rx.stage),unsigned(s.stepAtStop),
                s.completed,reads,s.startProof.activePolls,unsigned(s.startProof.ok()),v.flags);
        }
        assert(s.accepted && s.valid() && PXIeRingState(h)==PXIeRingDone);
        s.startProof.streamEcho^=1;
        assert(!s.startProof.ok() && !s.startProof.setupWord() && !s.valid());
        s.startProof.streamEcho^=1;
        assert(s.valid());
        assert(clocked==unsigned(sender) && armed==1 && (conditioned ? activity>seenAtArm:!activity));
        if (conditioned) assert(front.ok() && front.atArm==seenAtArm && observations==3);
        drain();
        assert(copies==reads && copies==(stop ? stop:windowCount) && out.highWater==1 && out.granted==copies+1);
        assert(out.completeDuo() && out.launchClosed && log.receipt(out,id,seq));
        assert(!log.receipt(out,id+1,seq) && !log.receipt(out,id,seq+1));
        auto *a=PXIeDuoStartWords(h,0),*b=PXIeDuoStartWords(h,1);
        for (unsigned j=0;j<32;++j)
            if (j!=25 && j!=31) assert((a[j]|(j==29 ? 64u:0u))==b[j]);
        assert(uint32_t(b[25])==0x3c076 && b[31]>=b[12]+s.points[copies].after);
        for (unsigned j=0;j<2;++j) {
            auto *flags=const_cast<uint64_t *>(PXIeDuoStartWords(h,j))+29;
            assert((*flags&0xff000000u)==coupled::stamp);
            *flags^=1u<<24;
            assert(!log.receipt(out,id,seq));
            *flags^=1u<<24;
        }
        assert(!log.receipt(out,id,seq^(1ull<<56)));
        out.launchTag=sender ? PXIeLaunchListener:PXIeLaunchSource;
        assert(!s.valid() && !log.receipt(out,id,seq));
        out.launchTag=role;
        out.launchClosed=false;
        assert(!s.valid() && !log.receipt(out,id,seq));
        out.launchClosed=true;
        out.pairedSelector=PXIeRingDuoTwenty;
        assert(!s.valid() && !log.receipt(out,id,seq));
        out.pairedSelector=method;
        assert(s.valid() && log.receipt(out,id,seq));
        const auto pulsesWritten=clocked,cycles=writes;
        task.run(true,transfer);
        assert(cycles==writes && pulsesWritten==clocked && s.accepted);
        if (file) {
            assert(fwrite(h,sizeof(*h),1,file)==1);
            assert(fwrite(a,8,64,file)==64);
            if (conditioned) {
                const auto &p=front.profile;
                const uint64_t values[]={front.key(),p.bias[0][analog::center],p.bias[1][analog::center],
                    p.cap[0],p.cap[1],front.serial.commands,front.serial.writes,front.armEvidence(),front.r.readyPolls,
                    front.serial.spent,front.setupUS,front.releaseUS,front.checks,front.termination()};
                assert(fwrite(values,sizeof values,1,file)==1);
            }
        }
        log.finish(out);
        assert(!log.ready());
    }
};
int main(int argc,char **argv) {
    static_assert(PXIeRingDuoStartTwenty==0x3f026 && PXIeRingDuoTwenty==0x3f018);
    assert(argc<=2);
    for (unsigned cold:{0u,2u,0x4000u,0x3c076u,3u}) {
        for (unsigned result:{0u,2u,0x4000u,0x3c076u,0x3c077u,0xffffffffu}) {
            start::Receipt t{};
            t.before=cold;t.streamSetup=result;
            assert(!t.setupWord());
            t.streamEcho=t.selected=0x3c077;
            assert(bool(t.setupWord())==start::setupStatus(cold,result));
            t.marker=1;
            assert(!t.setupWord());
        }
    }
    unsigned failed=0;
    for (bool sender:{true,false}) {
        auto run=[&](Scenario issue,unsigned i=0) {
            auto card=std::make_unique<Endpoint>(sender,false,issue,i);
            card->run(3,nullptr);
            ++failed;
        };
        for (auto issue:{Scenario::withdraw,Scenario::late,Scenario::stale}) for (unsigned i=0;i<(sender?5u:3u);++i) run(issue,i);
        for (auto issue:{Scenario::earlyMotion,Scenario::noEdge,Scenario::activePFI,Scenario::wrongCount,Scenario::overlapScenario,Scenario::cancelDuringDMA,
                         Scenario::wrongRole,Scenario::invalidMode,Scenario::badSelect,Scenario::badRelease,Scenario::terminal,Scenario::stall,Scenario::badCold,Scenario::badSetup}) run(issue);
        if (sender) run(Scenario::stuckLine);
        for (bool front:{false,true}) {
            for (auto issue:{Scenario::changedSelection,Scenario::lostSelection,
                             Scenario::wrongSelector,Scenario::notReleased}) {
                if (issue==Scenario::wrongSelector && sender && front) continue;
                if (issue==Scenario::notReleased && (!sender || !front)) continue;
                auto card=std::make_unique<Endpoint>(sender,front,issue,0);
                card->run(3,nullptr);
                ++failed;
            }
        }
        for (bool front:{false,true}) {
            if constexpr (coupled::save!=0) {
                auto card=std::make_unique<Endpoint>(sender,front,Scenario::good,0);
                card->run(0,nullptr);
            }
            for (unsigned early:{3u,coupled::save}) {
                FILE *file=nullptr;
                if (argc==2) {
                    std::string path=std::string(argv[1])+"/"+(sender?"A":"B")+
                        (front?"-front":"")+(early==3?"-short":"")+".bin";
                    file=fopen(path.c_str(),"wbx");
                    assert(file);
                }
                auto card=std::make_unique<Endpoint>(sender,front,Scenario::good,0);
                card->run(early,file);
                if (file) assert(!fclose(file));
            }
        }
    }
    printf("Dual start: 8 streams, %u full windows/card, 3-window stop, %u fail-closed tests\n",windowCount,failed);
}
