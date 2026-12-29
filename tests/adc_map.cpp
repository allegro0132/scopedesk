#define PXIE_TEST_BULK 1
#include "segment_bus.hpp"
#include "trim_bus.hpp"
#include "../Driver/Tomic/TomicCoreMap.hpp"
#include <cstdio>

namespace lr=topaz::analog::liveRef;
using ArmResult=CoreMap::Outcome;
static lr::Choice choice(unsigned step) {
    const auto key=pxieInputSetpoint(1000,-16,1-(step-1)/8,1,PXIeStampAPI);
    return lr::Choice{step+13,key,16,true,false,false,false,2};
}

struct MapChip:Chip {
    const TrimProof &original;
    unsigned detach=0,arms=0,miss=0,unsettled=0;
    bool loseRelease=false;
    ArmResult result=ArmResult::ok;
    explicit MapChip(const TrimProof &proof):original(proof) {
        incremental=true;
        selected=1;
        for (unsigned i=0;i<4;++i) {
            const auto &v=proof.after[i];
            chip[i].offset=v.offset;
            chip[i].gain=v.gain;
            chip[i].phase=v.phase;
        }
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        if (!available || dropped) std::fprintf(stderr,"late BAR %x removed=%u lost=%u access=%u arms=%u phase=%u writes=%u\n",a,detach,lostAt,access,arms,phase,writes);
        assert(available && !dropped);
        Chip::MemoryRead32(b,a,v);
        if (access==detach) available=0;
        if (a==0x20170 && !dropped) {
            // Distinct from DMA. No slot numbering may be assumed.
            const unsigned index=(slot-1)%4;
            constexpr unsigned physical[]={3,1,0,2};
            const auto lane=physical[index];
            const int shift=int(chip[lane].offset)-int(original.after[lane].offset);
            *v=unsigned((int(index)-2)*5+shift/8+int((slot/4)%3)-1)&1023;
        }
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(available && !dropped);
        if (a==0x20e54 || a==0x20e5c) {
            Chip::MemoryWrite32(b,a,v);
            return;
        }
        assert(cmd==2 && b==7);
        if (a==0x2016c) {
            assert(v==(reg(a)?0u:0x2000301u));
            reg(a)=v;
            return;
        }
        assert(a==0x20168 && reg(0x2016c)==0x2000301);
        if (v==2) {
            assert(reg(a)==0x60202004 && ++phase<=4);
            reg(a)|=natural?3u:1u;
            slot=0;
        } else if (v==4) {
            if (phase!=miss) reg(a)|=2;
        } else {
            assert(v==1);
            reg(a)=0x60202004;
            if (loseRelease && phase==miss) lostAt=access+1;
        }
    }
    void verify(unsigned core=4,int delta=0) {
        assert(cmd==0 && !dropped && !waiting && !reading && !serialStep);
        for (unsigned i=0;i<4;++i) {
            const auto &v=original.after[i];
            assert(chip[i].offset==unsigned(int(v.offset)+(i==core?delta:0)));
            assert(chip[i].phase==v.phase && chip[i].gain==v.gain && chip[i].trimmer==7 && !chip[i].go);
        }
    }
    bool run(CoreMap &s,const AnalogCal &t) {
        unsigned sel=selected;
        auto capture=[&]() {
            assert(phase==4 && sel==selected && !arms++);
            verify(s.point.lane(),s.point.delta());
            if (unsettled==1) selected^=1;
            if (unsettled==2) chip[0].gain++;
            if (unsettled==3) reg(0x2058)=0;
            if (unsettled==4) cmd=6;
            return result;
        };
        bool ok=s.run(this,7,*this,&available,&t,&original,456,choice(s.point.step),capture);
        if (ok) {
            assert(s.returned && s.stage==5 && s.frames==4 && s.writes==(natural?16u:20u));
            assert(!s.fifoFault && !s.trimFault && s.data.header[2]==s.point.token());
            assert(active==(s.point.delta()?2u:0u) && sel==selected && arms==1);
            verify();
            const auto cnt=access;
            assert(!s.run(this,7,*this,&available,&t,&original,456,choice(s.point.step),capture) && cnt==access);
        }
        assert(!accessesAfterLost && !startedOnce && !prepared);
        return ok;
    }
};

int main(int argc,char **argv) {
    auto cal=adc_fixture::withInternalTone(fixture());
    cal.elapsed=7000;
    Chip first;
    const auto factory=exercise(first,cal,true);
    const bool fixtureMode=argc==2 && !std::strcmp(argv[1],"--fixture");
    assert(fixtureMode || argc==1);
    auto write=[](const auto &v){assert(std::fwrite(&v,1,sizeof v,stdout)==sizeof v);};
    if (fixtureMode) {
        uint64_t v[16]{};
        cal.encode(v,456);
        write(v);write(cal.image);
    }
    unsigned total=0,q=0,ready=0;
    for (unsigned step=1;step<=16;++step) {
        MapChip chip(factory);
        chip.selected=step%5;chip.natural=step%2;
        CoreMap s{};
        s.point.step=step;
        if (!chip.run(s,cal)) {
            std::fprintf(stderr,"step=%u stage=%u fault=%u at=%x serial=%u query=%u writes=%u reads=%u\n",
                step,s.stage,s.trimFault,s.failedAt,chip.serialReads,chip.queries,chip.writes,chip.access);
            return 2;
        }
        assert(s.data.header[4]==topaz::dma::pair(1,PXIeADCMapBytes));
        if (fixtureMode) write(s.data);
        if (step==2) {
            total=chip.access;q=chip.queries;ready=chip.serialReads;
            assert((s.data.header[6]>>32)==91 && s.data.header[7]==topaz::dma::pair(20,4));
        }
    }
    if (fixtureMode) return 0;
    assert(total && q && ready);
    auto fails=[&](const auto &configure) {
        auto b=std::make_unique<MapChip>(factory);
        CoreMap s{};
        s.point.step=2;
        b->selected=2;
        configure(*b);
        assert(!b->run(s,cal) && s.stage!=5 && !b->accessesAfterLost);
        if (b->result==ArmResult::unsafe) assert(s.stage==3 && !s.returned && b->active==1);
        if (b->result==ArmResult::failed || b->miss) {assert(s.returned);b->verify();}
        if (b->miss || b->stuck==1 || b->corruptAfter) assert(!b->arms);
    };
    for (unsigned i=1;i<=total;++i) {
        fails([&](MapChip &x){x.lostAt=i;});
        fails([&](MapChip &x){x.detach=i;});
    }
    for (unsigned i=1;i<=q;++i) fails([&](MapChip &x){x.invalid=i;});
    for (unsigned i=1;i<=ready;++i) fails([&](MapChip &x){x.stall=i;});
    for (unsigned i=1;i<=4;++i) {
        fails([&](MapChip &x){x.unsettled=i;});
        fails([&](MapChip &x){x.miss=i;});
        fails([&](MapChip &x){x.chip[i-1].phase++;});
        fails([&](MapChip &x){x.chip[i-1].trimmer=6;});
    }
    for (unsigned i=1;i<=2;++i) {
        fails([&](MapChip &x){x.stuck=i;});
        fails([&](MapChip &x){x.configFault=i;});
        fails([&](MapChip &x){x.faultSleep=i;});
        fails([&](MapChip &x){x.offlineOnSleep=i;});
    }
    {
        auto b=std::make_unique<MapChip>(factory);
        b->miss=2;b->loseRelease=true;
        CoreMap s{};s.point.step=7;
        assert(!b->run(s,cal) && b->dropped && !b->arms && !s.returned && s.stage==2);
    }
    fails([](MapChip &x){x.result=ArmResult::failed;});
    fails([](MapChip &x){x.result=ArmResult::unsafe;});
    fails([](MapChip &x){x.corruptAfter=true;});
    fails([](MapChip &x){x.selected=5;});
    fails([](MapChip &x){x.reg(0x20168)|=1;});
    for (unsigned i:{0u,17u,65535u,UINT32_MAX}) {
        CorePoint pt{i};
        assert(!pt.valid() && !pt.accepts(choice(2)) && !pt.token());
    }
    for (unsigned i=1;i<=16;++i) {
        CorePoint pt{i};
        auto no=[&](auto edit) {auto c=choice(i);edit(c);assert(!pt.accepts(c));};
        no([](lr::Choice &c){c.batch=true;});
        no([](lr::Choice &c){c.hold=true;});
        no([](lr::Choice &c){c.traverse=true;});
        no([](lr::Choice &c){c.test=false;});
        no([](lr::Choice &c){c.quarter=3;});
        no([](lr::Choice &c){c.tiles=4;});
        no([](lr::Choice &c){c.io=pxieLiveDCKey(3);});
        no([](lr::Choice &c){c.io=pxieLiveIOWithBand(0,175);});
        no([](lr::Choice &c){c.io=0x51600100;});
        no([&](lr::Choice &c){c.key=pxieInputSetpoint(1000,16,1-pt.lane()/2,0,PXIeStampAPI);});
        assert(!pt.accepts(choice(i>8 ? 1:9)));
    }
    for (unsigned i=0;i<4;++i) {
        auto f=factory;
        if (!i) f.selected=5;
        auto t=cal;
        if (i==1) t.image[18048]^=1;
        if (i==2) t=fixture(112);
        if (i==3) t=fixture(896);
        CoreMap s{};
        s.point.step=2;
        auto b=std::make_unique<MapChip>(f);
        assert(!b->run(s,t) && !b->cfg && !b->access && !b->arms);
    }
    std::printf("ADC map faults: %u removals, %u missing reads, %u SPI faults and invalid choices passed\n",total,total,ready+q);

    std::printf("ADC core map: 16 controls and steps, %u reads, %u serial replies, %u ready checks\n",total,q,ready);
}
