#include "analog_bus.hpp"
#include <fstream>

using Check=analog::Qualify<AnalogBus,AnalogBus>;
using Sweep=analog::Sweep;

static Sweep run(AnalogBus &bus,const AnalogCal &cal,bool pass=false) {
    Sweep out;
    Check runner(&bus,7,bus,out,&bus.available);
    runner.run(&cal);
    if (pass && !out.ok()) fprintf(stderr,"failed %u at %x value %x stage %u reads %u\n",
        unsigned(out.control.error),out.control.errorAt,out.control.errorValue,out.stage,out.control.reads);
    assert(out.ok()==pass && out.control.finished && !bus.accessesAfterLost);
    const auto before=bus.access;
    runner.run(&cal);
    assert(bus.access==before);
    if (!pass) assert(out.control.error!=rec::Error::none);
    return out;
}

int main(int argc,char **argv) {
    const auto cal=tableFixture();
    AnalogBus b;
    auto out=run(b,cal,true);
    assert(b.cmd==0 && b.codes[0]==32768 && b.codes[1]==32768 && !b.latch);
    assert(b.writes==115 && b.sent==34 && b.phase==7 && b.serialReads==68);
    assert(b.events==2 && b.reg(0x2024c)==2 && b.source==0x80 && b.selectors==4);
    assert(out.mask[0]==3 && out.mask[1]==12 && out.control.flags==(rec::identified|rec::safe|rec::restored));
    std::vector<AnalogBus::Op> reference;
    reference.emplace_back(0x2024c,16);
    for (auto t:{10000,10000,500})
        reference.insert(reference.end(),{{0x20e5c,0xa0},{0x20e54,0x02520701},{0,t}});
    auto input=[&](unsigned i,unsigned code,unsigned shadow,bool cold,bool changed) {
        reference.insert(reference.end(),{{0x20e5c,0x180000+(i<<16)+code},{0x20e54,0x065a1701},
            {0x20e60,4},{0x20e5c,cold?0x111fd6dd:0x431f56dc},{0x20e54,0x0f422410+(i<<18)},
            {0x20e5c,shadow},{0x20e54,0x025e0701},{0,changed?30650:30000}});
    };
    input(0,32733,2,false,true); input(1,32778,10,false,true);
    for (unsigned code:{38733,26733,32733}) input(0,code,10,false,false);
    for (unsigned code:{38768,26788,32778}) input(1,code,10,false,false);
    input(0,32768,8,true,true); input(1,32768,0,true,true);
    reference.insert(reference.end(),{{0x20e5c,0x80},{0x20e54,0x02520701},{0,10000},{0x2024c,2}});
    assert(b.wire==reference);
    if (argc>=2) {
        std::ofstream stream(argv[1],std::ios::binary);
        uint64_t meta[16]{};
        out.encode(meta,0x1c8);
        stream.write(reinterpret_cast<char *>(meta),sizeof meta);
        for (auto &f:out.frame) stream.write(reinterpret_cast<char *>(f.raw),sizeof f.raw);
        stream.write(reinterpret_cast<const char *>(cal.image),sizeof cal.image);
        assert(stream.good());
    }
    if (argc==3 || argc==4) {
        auto other=withCaps(cal,0,0x72a8,0x4193);
        AnalogBus wire;
        wire.spanMV=fixtureSpan(argc>3 ? argv[3]:nullptr);
        analog::Sweep adjusted;
        analog::Qualify<AnalogBus,AnalogBus>(&wire,7,wire,adjusted,&wire.available).run(&other,wire.spanMV);
        assert(adjusted.ok());
        std::ofstream stream(argv[2],std::ios::binary);
        uint64_t meta[16]{};
        adjusted.encode(meta,0x1c9);
        stream.write(reinterpret_cast<char *>(meta),sizeof meta);
        for (auto &f:adjusted.frame) stream.write(reinterpret_cast<char *>(f.raw),sizeof f.raw);
        stream.write(reinterpret_cast<const char *>(other.image),sizeof other.image);
        assert(stream.good());
    }
    {
        AnalogBus q;
        q.natural=true; q.patterns[0]=1; q.patterns[1]=4;
        auto s=run(q,cal,true);
        assert(s.fifoWrites==28 && s.mask[0]==1 && s.mask[1]==4);
    }
    {
        AnalogBus q;
        q.patterns[0]=5; q.patterns[1]=10;
        run(q,cal,true);
    }
    for (unsigned f=1;f<=b.access;++f) {
        AnalogBus q;
        q.lostAt=f;
        run(q,cal);
        assert(q.cmd==0);
    }
    for (unsigned f=1;f<=b.serialReads;++f) {
        AnalogBus q;
        q.failReady=f;
        run(q,cal);
        assert(q.cmd==0 && q.sent==f/2 && q.events==2 && q.reg(0x2024c)==2);
    }
    for (unsigned f=1;f<=b.waitsCount;++f) {
        AnalogBus q;
        q.faultSleep=f;
        run(q,cal);
        AnalogBus u;
        u.offlineOnSleep=f;
        run(u,cal);
        assert(!q.cmd && !u.cmd);
    }
    for (unsigned f=1;f<=7;++f) {
        AnalogBus q;
        q.clipped=f;
        run(q,cal);
        assert(q.phase==f && !q.cmd && q.codes[0]==32768 && q.codes[1]==32768);
        AnalogBus n;
        n.noEdge=f;
        run(n,cal);
        assert(n.phase==f && !n.cmd);
    }
    for (unsigned k=0;k<12;++k) {
        AnalogBus q;
        auto table=cal;
        switch (k) {
            case 0: q.drift=4; break;
            case 1: q.inverted=1; break;
            case 2: q.crossTalk=1; break;
            case 3: q.patterns[0]=0; break;
            case 4: q.patterns[0]=5; break;
            case 5: q.configFault=1; break;
            case 6: q.configFault=2; break;
            case 7: q.available=0; break;
            case 8: table.matched=1; break;
            case 9: std::memset(table.image+388,0,304); break;
            case 10: q.cmd=6; break;
            default: q.reg(0x2016c)=1;
        }
        run(q,table);
        if (k>=7) assert(!q.writes);
    }
    for (unsigned initial:{0u,2u}) {
        AnalogBus q;
        q.reg(0x2024c)=initial;
        auto valid=run(q,cal,true);
        uint64_t meta[16]{};
        valid.encode(meta,0x1c8);
        assert(meta[10]>>32==(0x100007u|(initial<<8)|(initial<<24)) && q.reg(0x2024c)==initial);
        for (unsigned f:{1u,2u}) {
            AnalogBus bad;
            bad.reg(0x2024c)=initial;
            bad.eventFault=f;
            run(bad,cal);
            assert(!bad.cmd && bad.events==2 && (f==2 || (!bad.sent && bad.reg(0x2024c)==initial)));
        }
    }
    printf("Tomic front end: 7 independent raw frames, %u unplug points, %u serial faults and cleanup passed\n",b.access,b.serialReads);
}
