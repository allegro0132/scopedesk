#include "edge_events_bus.hpp"

using Reader=analog::EdgeTransfer<EdgeBus,EdgeBus>;
unsigned trials=0,boardOps=0,engineOps=0;

bool exercise(const AnalogCal &cal,const analog::Sweep &sweep,bool second,
              unsigned input=0,unsigned channel=0,unsigned scenario=0,unsigned lost=0,unsigned gone=0) {
    ++trials;
    EdgeBus d(second);
    auto &p=d.board;
    p.fault=input; d.fault=channel; d.scenario=scenario; p.lostAt=lost; d.gone=gone;
    analog::Edge e;
    Reader::Observer b(&d,7,d,e,&p.available);
    Reader f(b);
    f.run(&cal,&sweep,analog::FullTrigger::standard(second),d);
    const auto n=p.access+p.writes+d.io+d.writes;
    f.run(&cal,&sweep,analog::FullTrigger::standard(second),d);
    assert(n==p.access+p.writes+d.io+d.writes && !d.cmd && d.grants<=1 && p.armed<=1 && !p.pulses);
    assert(!d.startedOnce || d.stoppedOnce || f.bus.flags&retained);
    if (scenario && scenario<=6) assert(!d.startedOnce && !d.grants);
    analog::EdgeIndex idx;
    bool ok=analog::edgeWindows(e,f,analog::FullTrigger::standard(second),idx);
    if (input || channel || scenario || lost || gone) return ok;
    if (!ok) std::fprintf(stderr,"edge %u stage %u, flags %x polls %u, bus %u at %x, phase %u flags %x, changed %u, e.ok %d, f.ok %d\n",
        unsigned(e.control.error),e.stage,e.control.flags,e.control.polls,unsigned(f.bus.fault),f.bus.errorAt,
        unsigned(f.bus.failedAt),f.bus.flags,f.changed,e.ok(),f.ok());
    assert(ok && p.armed==1 && p.records==2 && p.steps==7 && d.grants==1 && d.confirm==2);
    assert(p.commands==52 && p.thresholdCount==4 && p.reg(0x20e00)==PXIeClockControl);
    assert(idx.slots[0].first==30975 && idx.slots[0].seek==247680);
    assert(idx.slots[1].first==31618 && idx.slots[1].seek==252928);
    assert(!analog::edgeWindows(e,f,analog::FullTrigger::standard(!second),idx));
    boardOps=p.access; engineOps=d.io;
    return true;
}

#include "edge_readout.hpp"

static void testFineTime(const analog::Sweep &sweep) {
    // Actual ten-word v90 packet. No device address or calibration image.
    uint64_t events[10]={
        0x400000041f545264ULL,0x600000041fa9cc23ULL,
        0xe00000041fa9cc23ULL,0xa00041fa9cc108abULL,
        0x800000000000120aULL,0x400000041fac654eULL,
        0x6000000420483506ULL,0xe000000420483506ULL,
        0xa0004204834f3483ULL,0x8000000000002072ULL
    };
    analog::EdgeIndex idx;
    assert(idx.parse(events,10,{73,171}));
    assert(idx.slots[0].first==34827 && idx.slots[0].seek==278528 && idx.slots[0].covers(283584));
    assert(idx.slots[1].first==64328 && idx.slots[1].seek==514560 && idx.slots[1].covers(519616));
    for (auto k:{3,8}) {
        const auto original=events[k];
        for (unsigned n=1;n<=128;++n) {
            events[k]=original+(uint64_t(19)<<12)-(uint64_t(n)<<12);
            assert(idx.parse(events,10,{73,171})==(n==19));
        }
        events[k]=original;
    }
    using Window=analog::EdgeWindow;
    Window pos;
    uint64_t s[8]={0,0,100000,5100000,4137,0,0,5100000};
    for (auto bounds : {PXIeTomicTDC{0,255},{80,180},{74,173},{117,118}}) {
        for (unsigned raw=0;raw<4096;++raw) {
            s[5]=(s[3]<<12)|raw;
            const bool borrow=raw<256 && raw>bounds.minCode;
            assert(pos.build(s,0,bounds));
            assert(pos.first==(borrow ? 30975u : 30976u));
            assert(pos.seek==(borrow ? 247680u : 247808u));
        }
    }
    s[3]=s[7]=260000;
    s[5]=(s[3]<<12)|80;
    assert(pos.build(s,0,{80,180}) && pos.first==0 && pos.seek==0);
    ++s[5];
    assert(!pos.build(s,0,{80,180})); // one fractional tick short
    s[5]+=256;
    assert(pos.build(s,0,{80,180}) && pos.first==0);
    for (auto bounds : {PXIeTomicTDC{0,0},{180,80},{1,256},{0,UINT32_MAX}}) {
        assert(!pos.build(s,0,bounds));
        auto bad=tableFixture(bounds.minCode,bounds.maxCode);
        EdgeBus d(false);
        analog::Edge e;
        Reader::Observer b(&d,7,d,e,&d.board.available);
        Reader f(b);
        f.run(&bad,&sweep,analog::FullTrigger::standard(false),d);
        assert(!e.ok() && !f.entered && !d.cmd && !d.grants &&
               !d.io && !d.writes && !d.board.access && !d.board.writes);
    }
}

int main(int argc,char **argv) {
    std::ofstream file;
    if (argc>=2) file.open(argv[1],std::ios::binary);
    auto cal=tableFixture();
    AnalogBus b;
    analog::Sweep s;
    analog::Qualify<AnalogBus,AnalogBus>(&b,7,b,s,&b.available).run(&cal);
    assert(s.ok());
    testFineTime(s);
    assert(argc<=3 || argc==5);
    for (uint64_t key:std::initializer_list<uint64_t>{0,69,65569,0x100000021ULL,UINT64_MAX-1,UINT64_MAX}) {
        EdgeBus d(false);
        analog::Edge e;
        Reader::Observer b(&d,7,d,e,&d.board.available);
        Reader f(b);
        f.run(&cal,&s,analog::FullTrigger(key),d);
        assert(!e.ok() && !d.cmd && !d.io && !d.writes && !d.board.access && !d.board.writes && !d.grants);
    }
    for (bool second:{false,true}) {
        auto other=withCaps(cal,0,0x72a8,0x4193);
        AnalogBus wire;
        wire.spanMV=fixtureSpan(argc>2 ? argv[2]:nullptr);
        analog::Sweep adjusted;
        analog::Qualify<AnalogBus,AnalogBus>(&wire,7,wire,adjusted,&wire.available).run(&other,wire.spanMV);
        assert(adjusted.ok());
        for (unsigned key=1;key<=68;++key)
            assert(pairFixture(second?other:cal,second?adjusted:s,second,0,0,0,0,nullptr,key));
        unsigned writing=0;
        if (argc==5) {
            char *end=nullptr;
            const auto key=std::strtoul(argv[3+second],&end,10);
            assert(end && !*end && key>=1 && key<=68);
            writing=unsigned(key);
        }
        assert(pairFixture(second?other:cal,second?adjusted:s,second,0,0,0,0,argc>=2?&file:nullptr,writing));
        for (unsigned j=1;j<=8;++j) assert(!pairFixture(cal,s,second,j,0,0,0));
        for (unsigned i=0;i<2;++i) {
            for (unsigned j=1;j<=25;++j) assert(!pairFixture(cal,s,second,0,i,j,0));
            for (unsigned j=1;j<=11;++j) assert(!pairFixture(cal,s,second,0,i,0,j));
        }
        assert(exercise(cal,s,second));
        for (unsigned i=1;i<=15;++i) assert(!exercise(cal,s,second,i));
        for (unsigned i:{1,2,3,5,6,7,8,9,10,11,12,13,16,17}) assert(!exercise(cal,s,second,0,i));
        for (unsigned i=1;i<=boardOps;++i) assert(!exercise(cal,s,second,0,0,0,i));
        for (unsigned i=1;i<=engineOps;++i) assert(!exercise(cal,s,second,0,0,0,0,i));
        for (auto i=1u;i<=8;++i) assert(!exercise(cal,s,second,0,0,i));
    }
    printf("Analog edge DMA: %u event tests and 162 full two-slot cases, 136 bound keys, 6 malformed requests passed\n",trials);
}
