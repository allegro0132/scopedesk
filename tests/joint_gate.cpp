#include "edge_bus.hpp"
#include "trim_bus.hpp"
#include "../Driver/Tomic/TomicJointGate.hpp"
#include <memory>
#include <string>
#include <cstring>
namespace gate=topaz::analog::jointgate;
namespace launch=topaz::launch;
namespace start=topaz::analog::comparator;
constexpr uint64_t epoch=1000000;

struct GateBus:InputBus {
    const bool sender,hit,echo;
    unsigned issue=0,chosen=0,polled=0,guard=0,lines=0,last=0,calls=0,selectorReads=0;
    PXIeBarrier tickets[6]{};
    GateBus(bool source,unsigned key,bool move,bool readback=false):
        InputBus(false),sender(source),hit(move),echo(readback) {
        PXIeTomicEdgeChoice x{};
        assert(pxieTomicEdgeChoice(key,&x));
        channel=x.input;rising=x.rising;
        ringMode=true;time=epoch;
        reg(0x20e00)=0x10df;
    }
    void delayUS(unsigned us) {
        if (us!=100) {
            InputBus::delayUS(us);
            if (issue==23 && arm && us==2000) time+=120000;
            return;
        }
        assert(cmd==2 && !gone);
        time+=us;
        for (unsigned i=0;i<5;i++) {
            auto &g=tickets[i];
            if (!PXIeWaiting(&g) || PXIeReleased(&g)) continue;
            constexpr unsigned reply[2][5]={{222000,271000,316000,325000,0},
                                            {220000,230000,278000,324000,326000}};
            assert(reply[sender][i]);
            if (time<epoch+reply[sender][i]) return;
            if (issue==40+i) return;
            if (issue==50+i) {PXIeCancel(&g);return;}
            if (issue==60+i) {g.released=g.waiting+1;return;}
            if (issue==70+i) {g.waiting^=1;return;}
            if (issue==80+i) {tickets[5].released=UINT64_MAX;return;}
            assert(PXIeAnswer(&g,g.waiting));
            return;
        }
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        InputBus::MemoryRead32(b,a,v);
        if (gone || *v==UINT32_MAX) return;
        if (a==start::input) {
            ++selectorReads;
            if (!echo) *v=!chosen?2:chosen==(sender?3:2)?(sender?0x46:3):0x3c076;
            if (issue==1+(chosen==0?0:armed?2:1)) *v=0x10230;
        }
        if (a==0x20a30) {
            if (issue==4+guard) *v=1;
            ++guard;
        }
        if (a==0x20a34 && issue==11) *v=1;
        if (a==launch::line) {
            if (!echo) *v=0;
            if (issue==24 && !chosen) *v=0x120;
            if (issue==25 && guard==4) *v=0x2322;
            if (issue==26 && armed && !arm) *v=0x120;
            if (issue==27 && lines==1 && guard==4) *v=echo?0:0x120;
        }
        if (a==0x201a0 && arm) {
            *v=polled>=6 && hit ?5:2;
            if ((issue==12 && !polled) || (issue==13 && polled==3)) *v=5;
            if (issue==14 && polled==6) *v=3;
            if (issue==15 && polled==7) *v=2;
            ++polled;
        }
        if (a==0x2109c && armed) {
            *v=hit && polled>6?96000+8192*polled:0;
            if (issue==16 && polled==4) *v=64;
            if (issue==17 && polled>6) *v=0;
            if (issue==18 && polled>6) *v|=2;
            if (issue==19 && polled>6) *v=128;
            if (issue==20 && !arm && polled==9 && ++last==2) *v+=8;
        }
        if (a==0x210a4 && armed) *v=issue==21 && polled==8;
        if (a==0x201f8 && issue==22 && polled==8) *v=0;
        if (a==0x20e00 && issue==28 && armed && !arm) *v=0x11df;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(cmd==2 && !gone && a!=0x20a30 && a!=0x20a34 && a!=0x20b1c);
        assert(a!=0x24800 && a!=0x26800);
        ++calls;
        if (a==launch::line) {
            assert(sender && lines<3);
            const unsigned expected[]={0x120,0x20,0};
            assert(v==expected[lines++]);
            if (v==0x120) assert(!arm && chosen==3 && reg(start::input)==gate::exported);
            reg(a)=v;return;
        }
        if (a==start::input && select==4) {
            assert(!arm && v!=0x454100 && v!=0x14000);
            if (v!=0x4000 && v!=gate::released && v!=0x10008) {
                if (sender) {
                    const unsigned expected[]={0x10000,0x10148,0x450148};
                    assert(chosen<3 && v==expected[chosen]);
                } else assert(v==(chosen?0x10108u:0x10000u));
            }
            ++chosen;reg(a)=v;return;
        }
        if (a==trig::rx && v==0x18000) {RecordBus::MemoryWrite32(b,a,v);return;}
        InputBus::MemoryWrite32(b,a,v);
    }
};

template<bool Source>
gate::Report exercise(GateBus &bus,unsigned key,const AnalogCal &cal,const analog::Sweep &sweep,bool good) {
    gate::Report q;
    gate::Trial<GateBus,GateBus,Source> d(&bus,7,bus,&bus.available,q,bus.tickets);
    d.run(&cal,&sweep,key);
    const auto &e=q.local.edge;
    const auto &r=e.control;
    if (good!=q.valid()) {
        fprintf(stderr,"src %u key %u hit %u issue %u expected %u valid %u error %u at %x value %x stage %u flags %x pins %u taken %u lines %u us %u arm %llu gates %u\n",
            Source,key,bus.hit,bus.issue,good,q.valid(),unsigned(r.error),r.errorAt,r.errorValue,e.stage,r.flags,q.local.pins,e.taken,bus.lines,r.elapsed,q.arm,q.confirmed);
        fprintf(stderr,"reads %u writes %u polls %u idle %u config %u ready %u commands %u serial %u wait %u count %u %u\n",
            r.reads,r.writes,r.polls,r.idlePolls,r.configPolls,r.readyPolls,e.commands,e.serialWrites,e.waitUS,
            r.reads-r.idlePolls-r.configPolls-r.readyPolls,r.writes-e.serialWrites-2*r.idlePolls);
    }
    assert(good==q.valid() && !bus.cmd && !bus.pulses && bus.armed<=1);
    auto calls=bus.calls,reads=bus.access;
    d.run(&cal,&sweep,key);
    assert(calls==bus.calls && reads==bus.access && !bus.cmd);
    if (good) {
        assert(!bus.arm && q.moved()==bus.hit && !bus.reg(launch::line));
        assert(bus.selectorReads==3);
        for (unsigned i=0;i<start::count;++i) {
            auto tampered=q;
            tampered.local.samples[i]=1;
            assert(!tampered.valid());
        }
        assert(bus.lines==(Source?3u:0u) && bus.steps==(Source?2u:0u));
        assert(bus.thresholdCount==(Source?4u:0u));
    }
    return q;
}

int main(int argc,char **argv) {
    assert(argc==2 || (argc==3 && !strcmp(argv[2],"--numeric")));
    auto cal=fixture();
    if (argc==3) {
        assert(fread(cal.image,1,sizeof cal.image,stdin)==sizeof cal.image && fgetc(stdin)==EOF);
        for (const auto &a:topaz::calibration::sections) {
            uint16_t sum=0;
            for (auto i=a.begin;i<a.end;++i) sum+=cal.image[i];
            cal.image[a.checksum]=uint8_t(sum);
            cal.image[a.checksum+1]=uint8_t(sum>>8);
        }
        cal.uniform=cal.matched=0;cal.check();assert(cal.ok());
    }
    AnalogBus prep;
    analog::Sweep sweep;
    analog::Qualify<AnalogBus,AnalogBus>(&prep,7,prep,sweep,&prep.available).run(&cal);
    assert(sweep.ok());
    // Keep the associated front-end sweep and actual trim readbacks
    // in a separate fixture. The live ABI only transports the gate pages.
    auto chip=std::make_unique<Chip>();
    auto trim=exercise(*chip,cal,true);
    std::ofstream setup(std::string(argv[1])+".setup",std::ios::binary);
    for (unsigned i=0;i<2;++i) {
        uint64_t t[16]{},s[16]{};
        trim.encode(t,456+i);
        sweep.encode(s,456+i);
        setup.write(reinterpret_cast<const char *>(t),sizeof t);
        setup.write(reinterpret_cast<const char *>(s),sizeof s);
        for (const auto &f:sweep.frame) setup.write(reinterpret_cast<const char *>(f.raw),sizeof f.raw);
    }
    setup.close();
    assert(setup.good());
    std::ofstream file(argv[1],std::ios::binary);
    auto emit=[&](const auto &x) {file.write(reinterpret_cast<const char *>(&x),sizeof x);};
    cal.elapsed=7011;
    uint64_t meta[16]{};
    for (unsigned i=0;i<2;++i) {
        cal.encode(meta,456+i);emit(meta);emit(cal.image);
    }
    unsigned passed=0,failed=0,corrupt=0;
    unsigned reads[2]{},ready[2]{};
    for (unsigned key=1;key<=68;++key) for (bool hit:{false,true}) for (bool echo:{false,true}) {
        for (unsigned i=0;i<2;++i) {
            auto bus=std::make_unique<GateBus>(!i,key,hit,echo);
            auto &b=*bus;
            auto p=i ? exercise<false>(b,key,cal,sweep,true):exercise<true>(b,key,cal,sweep,true);
            reads[i]=b.access;ready[i]=b.ready;
            assert(!gate::permits(&p,PXIeGateQuery) && gate::permits(&p,PXIeTopazQuery));
            p.published=true;
            assert(!gate::permits(&p,PXIeGateBegin) && !gate::permits(&p,PXIeComparatorBegin) &&
                !gate::permits(&p,PXIeLaunchBegin) && !gate::permits(&p,PXIeRingTwenty) &&
                !gate::permits(&p,PXIeManualBegin) && gate::permits(&p,PXIeTopazRecheck));
            uint64_t wire[64]{},first[16]{};
            for (unsigned j=0;j<4;++j) {
                assert(gate::permits(&p,PXIeGateQuery+j));
                assert(p.page(PXIeGateQuery+j,456+i,wire+16*j));
            }
            assert(p.page(PXIeGateBegin,456+i,first) && !memcmp(first,wire,sizeof first));
            assert(!p.page(PXIeGateTimes+1,456+i,first) && !p.page(PXIeGateTimes,0,first));
            emit(wire);++passed;
            auto deny=[&](auto &field,auto value) {
                auto was=field;field=value;
                if (p.valid()) fprintf(stderr,"mutation %u trial %u accepted\n",corrupt,passed);
                assert(!p.valid() && !gate::permits(&p,PXIeGateQuery) &&
                       !p.page(PXIeGateTimes,456+i,first));field=was;++corrupt;
            };
            for (auto &g:p.gates) {
                deny(g.offer,g.offer?0:1);
                deny(g.ack,g.ack?0:1);
            }
            for (unsigned j=0;j<PXIeComparatorSamples;++j) {
                auto &t=p.local.edge.point[j];
                deny(t.state,3);deny(t.status,0);deny(t.done,1);
                deny(t.raw,t.raw+3);deny(t.us,120000);
            }
            deny(p.local.edge.control.reads,p.local.edge.control.reads+1);
            deny(p.local.edge.control.writes,0);
            deny(p.local.edge.control.afterMask,0xfffe);
            deny(p.local.edge.control.ratio,6250);
            deny(p.local.pins,63);
            deny(p.source,!p.source);
            deny(p.enabled,i?7:0);deny(p.disabled,i?8:0);
            assert(p.valid());
        }
    }
    for (unsigned i=0;i<2;++i) {
        auto fault=[&](unsigned number,unsigned lost=0,unsigned busy=0,unsigned key=33) {
            auto s=std::make_unique<GateBus>(!i,33,true);
            auto &b=*s;
            b.issue=number;b.lostAt=lost;b.blocked=busy;
            auto p=i ? exercise<false>(b,key,cal,sweep,false):exercise<true>(b,key,cal,sweep,false);
            assert(!p.published && !gate::permits(&p,PXIeGateQuery));
            if (lost) assert(b.gone && b.access==lost);
            if (busy) assert(b.ready>=busy);
            if (key!=33) assert(!b.calls && !b.access);
            if (!b.gone && b.lines) assert(b.lines==3 && !b.reg(launch::line));
            ++failed;
        };
        for (unsigned n=1;n<=28;++n) if (n!=27 || !i) fault(n);
        for (unsigned base:{40u,50u,60u,70u,80u})
            for (unsigned j=0;j<(i?4:5);++j) fault(base+j);
        for (unsigned n=1;n<=reads[i];++n) fault(0,n);
        for (unsigned n=1;n<=ready[i];++n) fault(0,0,n);
        for (unsigned n:{0u,69u,1024u,~0u}) fault(0,0,0,n);
    }
    file.close();
    assert(file.good() && passed==544);
    printf("Joint analog START: %u paired trials, %u faults and %u report mutations, no DMA or software pulse\n",passed/2,failed,corrupt);
}
