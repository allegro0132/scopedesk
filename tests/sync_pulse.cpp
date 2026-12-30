#include "events_bus.hpp"
#include <memory>
#include "../Driver/Tomic/TomicLiveRef.hpp"
#include "../Driver/Tomic/TomicSyncPulse.hpp"

namespace cp=topaz::clockPulse;
struct MeterBus:EventsBus {
    uint32_t available=1;
    bool armed=false,completedRef=false,latched=false;
    unsigned pulses=0,confirmed=0,selected=0,restores=0,issue=0,ready=0;
    bool dividerOpen=false,enabledTClk=false;
    unsigned connects=0,disarms=0,txOn=0,txOff=0,txClear=0;
    PXIeBarrier tickets[6]{};
    unsigned role=0,answered=0,halt=99,fault=0,actions=0;
    unsigned detour=0;
    bool silence=false;
    bool receiver() const {return role==PXIeLiveBusListener;}
    bool event() const {return pulses || (receiver() && answered>=3 && !silence);}
    unsigned entries=0,part=0,ackIndex=0,stallAt=0;
    MeterBus(){
        time=1000000;
        queuedWithoutCredit=true;
        extent=topaz::dma::EventBatch<1>::extent;
        expectedIdle=reg(0x24800)=0x402;
        reg(0x2160)=0x1000c001;
        reg(0x2260)=0x1000c002;
        reg(0x20a58)=0x3c076;
        reg(0x20168)=0x60202004;
        reg(0x201f8)=0xc03;
        reg(0x20e58)=1;
        reg(0x210a4)=1;
        reg(0x201a0)=1;
    }
    void delayUS(unsigned u) {
        if (cmd==6) return EventsBus::delayUS(u);
        if (u==5) {
            assert(cmd==2 && receiver() && event() && answered==3 && detour);
            if (issue==29) time+=1000;
        } else if (u==200) {
            assert(cmd==2 && role && answered<5 && !grants);
            const auto n=answered;
            auto page=tickets+n;
            const auto ticket=PXIeWaiting(page);
            assert(ticket>0 && ticket<=time && !PXIeReleased(page));
            assert((n==0 || n==4) ? !reg(cp::Gate::line):
                   (receiver() ? !reg(cp::Gate::line):reg(cp::Gate::line)==0x102));
            assert(armed==(n>=2));
            if (n==2) assert(ready==2 && !event());
            if (n>=3) assert(event() && confirmed==2);
            if (halt==n) {
                switch (fault) {
                case 0:PXIeCancel(page);break;
                case 1:page->released=ticket+1;break;
                case 2:page->waiting--;break;
                case 3:break;
                case 4:PXIeCancel(tickets+5);assert(PXIeAnswer(page,ticket));break;
                default:assert(false);
                }
            } else {
                assert(PXIeAnswer(page,ticket));
                ++answered;
            }
        } else assert(cmd==2 && (u==500 || u==50));
        time+=u;
    }
    void ConfigurationWrite16(unsigned where,uint16_t value) {
        if (value==6) {
            assert(connects==1 && disarms==unsigned(role!=0) && reg(cp::armInput)==(role?0u:cp::armLocal) &&
                   (!role || (answered==5 && !reg(cp::Gate::line))) &&
                   enabledTClk && !grants && armed && latched && event() && confirmed==2 &&
                   reg(0x20e00)==cp::clockTDC);
        }
        EventsBus::ConfigurationWrite16(where,value);
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        EventsBus::MemoryRead32(b,a,v);
        if (offline && io>=offline) available=0;
        if (*v==UINT32_MAX) return;
        if (a==0x201a0 && armed) {
            if (!event()) {++ready;*v=issue==2 ? 10:issue==3 ? 3:5;}
            else if (issue==4) *v=5;
            else if (issue>=25 && (!detour++ || issue==26)) *v=14;
            else if (issue==27 && detour==2) *v=6;
            else if (issue==28 && detour==2) *v=5;
            else if (issue==30 && detour==2) *v=3;
            else if (issue==31 && detour==2) *v=0;
            else if (issue==32 && detour==2) *v=6;
            else if (issue==32 && detour==3) *v=14;
            else {*v=10;completedRef=latched=true;}
        }
        if (a==0x2109c) *v=armed && !completedRef ? 102400:0;
        if (a==0x210a4) {
            if (armed && latched) ++confirmed;
            *v=armed && !completedRef ? 0:1;
            if (issue==5 && confirmed==2) *v=0;
        }
        if (a==0x20910) *v=enabledTClk ? (pulses ? 0xc0000000u:0x80000000u):0;
        if (a==0x20914 && ++ackIndex>=stallAt && stallAt &&
            ackIndex-stallAt<topaz::record::maxPolls) *v=0x800000;
        if (a==0x20914 && (issue==1 || (issue==6 && pulses && !restores))) *v=0x800000;
        if (a==cp::Gate::line && txOn && !txOff) {
            if (issue==22) *v=0;
            if (issue==23) *v=0x2322;
            if (issue==24 && armed) *v=0;
        }
        if (a==cp::armInput && issue==11 && !connects) *v=8;
        if (a==cp::armInput && issue==12 && connects && !disarms) *v=4;
        if (a==cp::armInput && connects && !disarms && (issue==16 || issue==17 ||
            (issue==18 && !armed) || (issue==19 && pulses) || (issue==20 && !pulses))) *v=0;
        if (a==cp::armInput && issue==13 && armed && !pulses) *v=3;
        if (a==cp::armInput && issue==14 && pulses && !disarms) *v=8;
        if (a==cp::armInput && issue==15 && disarms) *v=2;
        if (a==0x20a30 && issue==7 && !selected) *v=0x152;
        if (a==0x20e00 && issue==8 && restores) *v=cp::clockTDC;
        if (a==0x22a0 && !startedOnce) *v=40;
        if (a==0x20a58) *v=reg(0x20b1c)?0x46u:0x3c076u;
        if (a==0x201f8 && issue==9 && pulses) *v|=0x100;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        if (a==0x26810) {
            assert(cmd==6 && enabled && latched && v==48 && ++grants==1 && prepared==3 && !completed);
            const uint64_t raw=(100237ull<<12)|0x565;
            const uint64_t words[]={2ull<<61|100000,3ull<<61|100256,7ull<<61|100451,
                5ull<<61|raw,4ull<<61|519};
            for (int j=0;j<5;++j) pxie::putLE64(data[0]+j*8,issue==10 && j==4 ? words[3]:words[j]);
            reg(0x26810)=8;reg(0x22a0)=40;
            return;
        }
        if (a<0x20000 || a==0x26904 || a==0x26800 || a==0x26818)
            return EventsBus::MemoryWrite32(b,a,v);
        assert(b==7 && cmd==2);
        ++writes;
        switch (a) {
        case cp::Gate::line:
            assert(role==1 && !grants && actions++<3);
            if (v==0x102) {assert(!armed && answered==1 && !txOn);++txOn;}
            else if (v==2) {assert(txOn && !txOff);++txOff;}
            else {assert(!v && txOff && !txClear && disarms);++txClear;}
            break;
        case 0x20a08:
            assert((role && !v && answered>=4) || (!armed && !enabledTClk && !dividerOpen));
            if (v==(receiver()?8u:2u)) {assert(!entries && !selected && !connects && !disarms);++connects;}
            else {assert(!v && connects==1 && !disarms);++disarms;}
            break;
        case 0x20914:
            if (v==2) {assert(enabledTClk && !selected && !armed && reg(cp::rx)==0x207048);++selected;}
            else if (v==0x200) {assert(selected && !armed);++restores;}
            else {
                assert(!receiver() && (!role || answered==3) && v==0x80 && selected==1 && !restores && armed && !grants &&
                       !pulses && ready==2 && enabledTClk && !dividerOpen);++pulses;
            }
            return;
        case 0x20900: case 0x20904: case 0x20908: {
            assert(!armed && dividerOpen);
            const uint32_t slot=(a-0x20900)/4;
            assert(slot==part++);
            const uint32_t profile[]={30,25,0x704};
            assert(v==(entries==1 ? profile[slot]:0));
            break;
        }
        case 0x20910:
            assert(!armed);
            if (v==1) {
                assert(!dividerOpen && entries<2);
                ++entries;part=0;
                dividerOpen=true;
            } else if (v==0x100) {
                assert(dividerOpen);
                dividerOpen=false;
            } else if (v==2) {
                assert(!dividerOpen && !enabledTClk && part==3 && entries==1);
                enabledTClk=true;
            } else {
                assert(v==0x200 && !dividerOpen && entries==2);
                enabledTClk=false;
            }
            return;
        case 0x20e00:assert(!armed && (v==cp::clockTDC || v==cp::clockIdle));break;
        case 0x20e5c:assert(!armed && v==(0x810180u|PXIeADCMode));break;
        case 0x20e54:assert(!armed && v==0x02021710);break;
        case 0x20e0c:assert(v==0x200020 || v==0x20002c || v==0x20002e);break;
        case 0x20290:assert(v==1);break;
        case 0x20298:assert(v==66);break;
        case 0x202a0:assert(v==1);break;
        case 0x2102c:v=0;break;
        case 0x20420:v&=~(1u<<27);break;
        case 0x20184:
            if (v==1) {assert(!armed && !pulses && selected && !reg(0x26810) && !startedOnce);armed=true;}
            if (v==0x24) armed=false;
            if (v==0x10004) assert(!armed && selected && restores);
            break;
        case 0x20a58:case 0x20a5c:case 0x20a54:case 0x20a50:
        case 0x20b1c:case 0x2104c:case 0x20780:case 0x2024c:case 0x20424:
        case 0x2042c:case 0x20294:case 0x2029c:case 0x201cc:case 0x201c8:
        case 0x201d0:case 0x21088:case 0x21038:case 0x21014:case 0x21010:
        case 0x31054:case 0x31000:case 0x21098:case 0x202a4:break;
        default: fprintf(stderr,"Unexpected BAR write %x %x\n",a,v);assert(false);
        }
        reg(a)=v;
    }
};

static void model() {
    constexpr unsigned phases=16;
    unsigned checks=0;
    for (PXIeTomicTDC cal:{PXIeTomicTDC{73,171},PXIeTomicTDC{75,178}}) {
        const auto lo=cal.minCode,hi=cal.maxCode;
        for (unsigned phase=0;phase<phases;++phase)
            for (auto raw:{lo-1,lo,lo+1,hi-1,hi,hi+1})
                for (int sync:{-256,-2,-1,0,1,2,31,195,256}) {
                    const uint64_t start=(1ull<<48)+7,ref=start+1024;
                    const auto tag=(ref-19)*4096+phase*256+raw;
                    uint64_t words[]={2ull<<61|start,5ull<<61|tag,3ull<<61|ref,
                                      7ull<<61|(ref+sync),4ull<<61|(ref+sync-start+68)};
                    cp::Reading m;
                    assert(m.parse(words,5,cal,start-1));
                    const int expected=(16*sync-int(phase))*int(hi-lo)+
                        int(raw<lo?0:raw>hi?hi-lo:raw-lo);
                    assert(m.units==expected && m.width==hi-lo);
                    const auto savedStop=words[4];
                    for (unsigned trail:{65u,66u,74u,75u}) {
                        words[4]=4ull<<61|(ref+sync-start+trail);
                        assert(cp::Reading{}.parse(words,5,cal,start-1)==(trail==66 || trail==74));
                    }
                    for (int extra:{-257,257}) {
                        words[3]=7ull<<61|(ref+extra);
                        words[4]=4ull<<61|(ref+extra-start+68);
                        assert(!cp::Reading{}.parse(words,5,cal,start-1));
                    }
                    words[3]=7ull<<61|(ref+sync);
                    words[4]=savedStop;
                    assert(!m.parse(words,5,cal,start-1) && !cp::Reading{}.parse(words,5,cal,start));
                    for (auto &v:words) {
                        const auto saved=v;
                        v=0;
                        assert(!cp::Reading{}.parse(words,5,cal,start-1));
                        v=saved;
                    }
                    ++checks;
                }
    }
    assert(checks==1728);
}
static void admission() {
    using topaz::oscillator::live::Session;
    for (unsigned role:{1u,2u}) {
        Session osc{};
        osc.sequence=2;osc.ordinal=3;osc.step=1;osc.current=21223;osc.role=role;osc.reference=900;
        topaz::analog::liveRef::Journal j{};
        j.lastReference=900;
        j.ordinal=3;j.pending=true;j.stopped={0,1,false,true,false};
        j.acceptedBus=pxieLiveBusKey(role,0,0,20);
        j.diagnosticBus=role==1;j.busListener=3;j.busReadyUS=888;
        cp::Session s{};
        auto token=[](unsigned n){return cp::Token{(2ull<<32)|PXIeSyncPulseTag|n};};
        const unsigned tag=role==1 ? PXIeSyncPulseTx:PXIeSyncPulseRx;
        cp::Session together{};
        for (unsigned n=1;n<=64;++n) {
            cp::Token a{(2ull<<32)|tag|n},other{a.wire^0x10000};
            assert(together.accepts(a,osc,j) && !together.accepts(other,osc,j));
            if (n>1) assert(!together.accepts(token(n),osc,j) && !s.accepts(a,osc,j));
            together.pending=a.wire;
            assert(together.finish(a,1000+10*n,1005+10*n));
            auto t=token(n);
            assert(s.accepts(t,osc,j) && !s.accepts(token(n-1),osc,j) && !s.accepts(token(n+1),osc,j));
            auto k=j;k.stopped.fromPair=true;assert(!s.accepts(t,osc,k));
            k=j;k.diagnosticBus=!k.diagnosticBus;assert(!s.accepts(t,osc,k));
            k=j;k.lastReference--;assert(!s.accepts(t,osc,k));
            k=j;k.ordinal++;assert(!s.accepts(t,osc,k));
            k=j;k.acceptedBus=pxieLiveBusKey(role,0,0,175);assert(!s.accepts(t,osc,k));
            auto alt=osc;alt.step=5;assert(!s.accepts(t,alt,j));
            alt=osc;alt.role=3-role;assert(!s.accepts(t,alt,j));
            alt=osc;alt.pending=1;assert(!s.accepts(t,alt,j));
            alt=osc;alt.sequence++;assert(!s.accepts(t,alt,j));
            s.pending=t.wire;
            assert(!s.accepts(t,osc,j));
            const auto prior=s.prior(900);
            assert(!s.finish(token(n+1),prior+2,prior+4) && !s.finish(t,prior+2,prior+2));
            assert(s.finish(t,prior+2,prior+4) && !s.finish(t,prior+2,prior+4));
        }
        assert(!s.accepts(token(65),osc,j));
    }
}
static void paired() {
    unsigned cases=0;
    for (unsigned role:{1u,2u}) {
        for (unsigned k=0;k<44;++k) {
            auto owner=std::make_unique<MeterBus>();
            auto &b=*owner;
            b.role=role;
            cp::Probe<MeterBus,MeterBus> p(&b,7,b,&b.available);
            p.bridge.role=role;
            p.bridge.pages=b.tickets;
            bool valid=k==0 || k==1 || k==2;
            if (k==1) b.issue=16;
            if (k==2) b.issue=22;
            if (k>=3 && k<28) {b.halt=(k-3)/5;b.fault=(k-3)%5;}
            if (k==28) b.tickets[1].waiting=1;
            if (k==29) b.tickets[4].released=1;
            if (k==30) p.bridge.pages=nullptr;
            if (k==31) p.bridge.role=3;
            if (k==32) p.expectedTX=b.receiver()?0x102:0;
            if (k==33) b.issue=b.receiver()?12:23;
            if (k==34) b.issue=b.receiver()?13:24;
            if (k==35) {b.silence=true;b.issue=4;}
            if (k>=36) {
                b.issue=25+k-36;
                valid=b.receiver() && (k==36 || k==38 || k==39);
            }
            const bool ok=p.run(b,{0,1,false,true,false},{73,171},250);
            assert(ok==valid && !b.armed && !b.cmd && !b.reg(cp::Gate::line) && !b.reg(cp::armInput));
            assert(!b.enabledTClk && !b.dividerOpen && b.txOn==b.txOff && b.txOff==b.txClear);
            assert(!b.receiver() || (!b.txOn && !b.pulses && !p.issued));
            assert(b.connects==b.disarms && b.pulses<=1 && b.prepared==b.completed);
            if (valid) {
                if (k>=36) {
                    assert(p.latch.elapsedUS==8 && p.latch.after==(k==36 ? 10u:k==38 ? 6u:5u));
                    assert(p.polling()==(p.r.polls|(8u<<20)|(p.latch.after<<16)));
                }
                assert(b.grants==1 && p.bridge.sealed() && p.issued==!b.receiver());
                assert(p.bridge.code()==((role<<4) | (role==1 && k!=2 ? 0x40u:0u)));
                assert(p.armActive==(k==1 ? 0u:b.receiver()?8u:2u));
            } else assert(!b.grants && !b.startedOnce);
            ++cases;
        }
    }
    printf("Paired TDC: %u trials, five tickets, one sender, zero receiver pulses and release before DMA passed\n",cases);
}
static void checkpoints() {
    for (unsigned role:{1u,2u}) for (unsigned band:{20u,175u,300u}) {
        topaz::oscillator::live::Session o{};
        o.current=21223;o.role=role;o.sessionUS=101;
        topaz::analog::liveRef::Journal j{};
        j.pending=true;j.stopped={0,1,false,true,false};
        j.acceptedBus=pxieLiveBusKey(role,0,0,band);
        j.diagnosticBus=role==1;j.busListener=3;j.busReadyUS=888;
        assert(pxieInternalClockRoute(role,j.acceptedBus));
        for (unsigned bad:{UINT32_MAX,0u,0x53acc000u,0x53cac000u,j.acceptedBus|1u,
                           j.acceptedBus|4u,j.acceptedBus|0x100u,pxieLiveBusKey(3-role,0,0,band)})
            assert(!pxieInternalClockRoute(role,bad));
        cp::Session book{};
        for (unsigned step=1;step<=4;++step) {
            o.sequence=step+5;o.step=step==4?6:step;
            o.ordinal=j.ordinal=4*step;o.reference=j.lastReference=step*10000;
            if (step>=3) {
                cp::Token t{(uint64_t(o.sequence)<<32)|(role==1?PXIeSyncPulseTx:PXIeSyncPulseRx)|1};
                auto alt=o;alt.sessionUS++;
                assert(!book.accepts(t,alt,j));
                alt=o;alt.sequence+=1;
                assert(!book.accepts({t.wire+(1ull<<32)},alt,j));
                auto broken=book;broken.checkpoint=step-2;
                assert(!broken.accepts(t,o,j));
                broken=book;broken.index=32;
                assert(!broken.accepts(t,o,j));
                assert(!book.accepts({(uint64_t(o.sequence)<<32)|PXIeSyncPulseTag|1},o,j));
            }
            for (unsigned n=1;n<=33;++n) {
                const auto base=uint64_t(o.sequence)<<32;
                const cp::Token t{base|(role==1?PXIeSyncPulseTx:PXIeSyncPulseRx)|n};
                assert(book.accepts(t,o,j) && !book.witnessed(o));
                book.pending=t.wire;
                assert(book.finish(t,o.reference+10*n,o.reference+10*n+2));
                book.accepted(o);
                assert(book.witnessed(o)==(n==33));
            }
            if (step<3) continue;
            // Recheck only after exactly two complete batches. Exercise
            // both the untrimmed and once-trimmed terminal states.
            auto end=o;auto raw=j;auto test=book;
            ++end.sequence;end.step=4;
            end.ordinal=raw.ordinal=o.ordinal+128;
            end.reference=raw.lastReference=o.reference+10000;
            const uint64_t tok=(uint64_t(end.sequence)<<32)|(role==1?PXIeSyncPulseTx:PXIeSyncPulseRx);
            for (unsigned n=1;n<=33;++n) {
                const cp::Token t{tok|n};
                auto bad=end;++bad.current;
                assert(!test.accepts(t,bad,raw));
                for (unsigned span:{0u,4u,64u,127u,129u,256u}) {
                    auto x=raw;bad=end;
                    bad.ordinal=x.ordinal=o.ordinal+span;
                    assert(!test.accepts(t,bad,x));
                }
                auto wrong=raw;wrong.diagnosticBus=!j.diagnosticBus;
                assert(!test.accepts(t,end,wrong));
                auto stale=test;stale.checkpoint=2;
                assert(!stale.accepts(t,end,raw));
                assert(!test.accepts({tok|uint64_t(n+1)},end,raw));
                assert(!test.witnessed(end) && test.accepts(t,end,raw));
                test.pending=t.wire;
                assert(test.finish(t,end.reference+5*n,end.reference+5*n+1));
                test.accepted(end);
                assert(test.witnessed(end)==(n==33));
            }
            assert(test.checkpoint==5 && !test.accepts({tok|34},end,raw));
            ++end.sequence;
            assert(!test.accepts({(tok+(1ull<<32))|1},end,raw));
        }
        assert(!book.accepts({(uint64_t(o.sequence)<<32)|(role==1?PXIeSyncPulseTx:PXIeSyncPulseRx)|34},o,j));
        ++o.sessionUS;
        assert(!book.witnessed(o));
    }
    puts("Clock qualification: 20, 175 and 300 MHz, zero, pilot, correction, refinement and 128-pair post-check require same code, session and 33 receipts");
}
int main() {
    checkpoints();
    paired();
    model();
    admission();
    unsigned reads=0;
    for (unsigned issue=0;issue<=21;++issue) {
        auto board=std::make_unique<MeterBus>();
        auto &b=*board;
        b.issue=issue;
        cp::Probe<MeterBus,MeterBus> p(&b,7,b,&b.available);
        if (issue==17) p.expectedArm=2;
        if (issue==21) p.expectedArm=0;
        const bool valid=!issue || issue==16;
        const bool ok=p.run(b,{0,1,false,true,false},{73,171},250);
        if (ok!=valid) fprintf(stderr,"mode %u stage %u err %u at %x last %x flags %x link %u at %x ready %u confirms %u status %x tags %x\n",
            issue,p.stage,unsigned(p.r.error),p.r.errorAt,p.r.errorValue,p.r.flags,unsigned(p.bus.fault),
            p.bus.errorAt,b.ready,b.confirmed,p.statusWord,p.tags);
        assert(ok==valid && !b.cmd && !b.armed && b.selected==b.restores);
        if (ok) {
            assert(p.countProof==15 && p.routeProof==0x7f && p.armBefore==0 && p.armActive==(issue==16 ? 0u:2u) && p.armAfter==0);
            assert(b.entries==2 && !b.dividerOpen && !b.enabledTClk && b.part==3 &&
                   !b.reg(0x20900) && !b.reg(0x20904) && !b.reg(0x20908) &&
                   p.programmed && p.cleared && p.dividerWrites==0xfff && p.dividerAcks==0xfff &&
                   p.ackPolls==21 && p.dividerStatus==0x4764 && p.captureStatus==0xc03);
            reads=b.io;
            assert(p.delta(5)==32749 && p.delta(4)==33031 && p.delta(7)==32963);
        } else assert(p.delta(5)==65535);
        if (ok) assert(p.reading.units==305298 && p.reading.width==98 && p.reading.ref==100256 &&
                       p.reading.sync==100451 && b.grants==1 && b.pulses==1 && p.released);
        if (!valid && issue!=8 && issue!=10 && issue!=15) assert(!b.grants && !b.startedOnce);
        assert(!b.reg(cp::armInput) && b.connects==b.disarms && b.connects<=1);
        if (issue==11) assert(!b.connects && !b.entries);
        if (issue==12 || issue==17 || issue==21) assert(!b.entries && p.released);
        if (issue==15) assert(!p.released);
        assert(b.reg(0x20e00)==cp::clockIdle && b.reg(0x20b1c)==0);
    }
    for (unsigned check=1;check<=21;++check) {
        auto board=std::make_unique<MeterBus>();
        auto &b=*board;
        b.stallAt=check;
        cp::Probe<MeterBus,MeterBus> p(&b,7,b,&b.available);
        assert(!p.run(b,{0,1,false,true,false},{73,171},250));
        assert(!b.cmd && !b.armed && !b.dividerOpen && !b.enabledTClk && b.pulses<=1 &&
               b.entries<=2 && b.connects==b.disarms && !b.reg(cp::armInput) && b.prepared==b.completed && p.r.error!=topaz::record::Error::none);
        if (check<=12) assert(!b.startedOnce && !b.grants);
        if (check>=14 && check<=20) assert(!p.cleared && !p.released);
        if (check<=8) assert(!p.programmed && !b.pulses);
    }
    for (unsigned drop=0;drop<2;++drop) for (unsigned i=1;i<=reads;++i) {
        auto board=std::make_unique<MeterBus>();
        auto &b=*board;
        if (drop) b.offline=i; else b.gone=i;
        cp::Probe<MeterBus,MeterBus> p(&b,7,b,&b.available);
        assert(!p.run(b,{0,1,false,true,false},{73,171},250));
        assert(!b.cmd && (b.prepared==b.completed || (p.bus.flags&retained)));
    }
    {
        auto board=std::make_unique<MeterBus>();
        auto &b=*board;
        b.hung=true;
        cp::Probe<MeterBus,MeterBus> p(&b,7,b,&b.available);
        assert(!p.run(b,{0,1,false,true,false},{73,171},250));
        assert(!b.cmd && b.prepared==3 && !b.completed && (p.bus.flags&retained));
    }
    printf("Clock pulse: 1728 signed values, 128 session steps, %u missing reads and removals, hung engine retained\n",reads);
    puts("Clock pulse: one release, exact five-word timing, two consistent arm echoes, 20 injected faults and 21 stuck acknowledgements passed");
}
