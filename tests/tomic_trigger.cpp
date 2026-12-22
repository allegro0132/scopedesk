#include "edge_fast_bus.hpp"
#include "band_fixture.hpp"

// Cover every legal request without presetting the comparator outputs.
// Capture the serial writes so the NI emulator can check the actual wire order.
static void experiment(const AnalogCal &cal,const analog::Sweep &sweep,uint64_t key,bool report) {
    FastBus bus(false);
    const unsigned mv=sweep.profile.rangeMV;
    bus.board.spanMV=mv;
    bus.board.bandMHz=sweep.profile.bandMHz;
    const bool selectable=key>=1 && key<=68;
    const unsigned slot=selectable ? unsigned(key-1) : 0;
    const int level=5*(int(slot/4)-8);
    bus.board.channel=slot%2;
    bus.board.rising=slot%4<2;
    analog::FullTrigger request(key);
    PXIeTomicEdgeChoice choice{};
    PXIeTomicPlan p{};
    assert(selectable==request.decode(choice));
    const int bound=mv<=100 ? 0:mv==200 ? 5:mv==500 ? 20:40;
    const bool valid=selectable && level>=-bound && level<=bound;
    assert(valid==bool(pxieTomicEdgePlanForRange(cal.image,sizeof cal.image,key,sweep.profile.filterMHz(),mv,&p)));
    auto session=std::make_unique<fast::Session>();
    unsigned closes=0;
    const bool ok=session->acquire(&bus,7,bus,&bus.board.available,&cal,&sweep,request,bus,
        [&](auto *b,const auto &) { assert(!bus.cmd && b==&bus); ++closes; });
    assert(ok==valid && closes==1 && !bus.cmd && !bus.board.pulses && !session->framesRead());
    if (!valid) {
        assert(!bus.io && !bus.writes && !bus.board.access && !bus.board.writes &&
               !bus.board.armed && !bus.startedOnce && !bus.grants);
        return;
    }
    assert(choice.input==bus.board.channel && choice.rising==bus.board.rising && choice.levelMV==level);
    const auto &e=session->report();
    assert(e.selection==key && e.rising==bus.board.rising && e.channel==bus.board.channel && e.ok());
    assert(bus.board.armed==1 && bus.board.records==2 && bus.board.steps==7 && bus.grants==1);
    assert(!fast::timingOK(e,session->events(),analog::FullTrigger(key<65 ? key+4:key-4)));
    uint64_t meta[16]{};
    e.meta(meta,1);
    assert((meta[6]>>48)==sweep.profile.key() && e.profile.sameInputs(sweep.profile));
    assert(meta[4]==((uint64_t(e.rising)<<32)|(key<<16)|e.channel));
    assert(e.profile.low[e.channel]==p.lowDAC && e.profile.high[e.channel]==p.highDAC);
    std::vector<unsigned> levels,source,bias;
    for (const auto &op:bus.board.serial) {
        if (op.first==0x06561701) levels.push_back(op.second);
        if (op.first==0x02520701) source.push_back(op.second);
        if (op.first==0x065a1701) bias.push_back(op.second);
    }
    assert((source==std::vector<unsigned>{0xa0,0xa0,0xa0,0xa1+e.channel,0x80}));
    assert((levels==std::vector<unsigned>{0x180000+(p.highDAC<<4),0x190000+(p.lowDAC<<4),
                                          0x180000,0x190000}));
    assert(bias.size()==13);
    if (report) {
        std::printf("%u %u %u %d %u %u",e.selection,e.channel,e.rising,level,levels[0],levels[1]);
        for (auto word:bias) std::printf(" %u",word);
        std::puts("");
    }
}

static void widths(const AnalogCal &cal) {
    // Compare each setting with the previous replay format. Only the
    // comparator that rearms the edge may move, on the 2 V preset.
    for (const auto mv:{1000u,2000u,5000u,10000u}) {
        for (unsigned key=1;key<=68;++key) {
            PXIeTomicPlan old{},next{},current{};
            PXIeTomicEdgeChoice choice{};
            assert(pxieTomicEdgeChoice(key,&choice));
            assert(pxieTomicEdgePlanForAPI(cal.image,sizeof cal.image,key,20,mv,0x51600065,&old));
            assert(pxieTomicEdgePlanForAPI(cal.image,sizeof cal.image,key,20,mv,0x51600066,&next));
            assert(pxieTomicEdgePlanForRange(cal.image,sizeof cal.image,key,20,mv,&current));
            assert(current.lowDAC==(PXIeStampAPI<0x51600066 ? old:next).lowDAC &&
                   current.highDAC==(PXIeStampAPI<0x51600066 ? old:next).highDAC);
            assert(old.offsetDAC==next.offsetDAC && old.adc==next.adc && old.actualRange==next.actualRange);
            assert(old.actualOffset==next.actualOffset && old.offsetSlope==next.offsetSlope);
            if (mv!=2000) {
                assert(old.lowDAC==next.lowDAC && old.highDAC==next.highDAC);
            } else {
                assert(0.14 < next.highV-next.lowV && next.highV-next.lowV < 0.15);
                if (choice.rising) {
                    assert(old.highDAC==next.highDAC && old.highV==next.highV);
                    assert(next.lowDAC<old.lowDAC && next.lowV<old.lowV);
                } else {
                    assert(old.lowDAC==next.lowDAC && old.lowV==next.lowV);
                    assert(next.highDAC>old.highDAC && next.highV>old.highV);
                }
            }
        }
    }
    auto failed=[&](double width,double level,bool rising){
        const auto p=pxieTomicResolveWidth(cal.image,sizeof cal.image,0,1000000,0,20,2000,0,rising,level,width);
        assert(p.status==PXIeTomicLevelLimit);
    };
    failed(-0.1,0,true);
    failed(2.001,0,false);
    failed(__builtin_nan(""),0,true);
    failed(__builtin_inf(),0,false);
    failed(0.090,0.98,false);
    failed(0.090,-0.98,true);
}

int main(int argc,char **argv) {
    const unsigned selected=argc!=2 ? 0u :
        !std::strcmp(argv[1],"--emit") ? 1000u :
        !std::strcmp(argv[1],"--emit-2") ? 2000u :
        !std::strcmp(argv[1],"--emit-5") ? 5000u :
        !std::strcmp(argv[1],"--emit-wide") ? 10000u : 0u;
    assert(argc==1 || selected);
    const bool report=selected!=0;
    auto cal=withCaps(tableFixture(),0,0x72a8,0x4193);
    widths(cal);
    AnalogBus bus;
    analog::Sweep sweep;
    analog::Qualify<AnalogBus,AnalogBus>(&bus,7,bus,sweep,&bus.available).run(&cal);
    assert(sweep.ok());
    for (unsigned i=0;i<=69;++i) experiment(cal,sweep,i,selected==1000);
    for (unsigned mv : {2000u,5000u,10000u}) {
        AnalogBus board;
        board.spanMV=mv;
        analog::Sweep atten;
        analog::Qualify<AnalogBus,AnalogBus>(&board,7,board,atten,&board.available).run(&cal,mv);
        assert(atten.ok() && !atten.profile.sameInputs(sweep.profile));
        assert(atten.profile.cap[0]==0x2222 && atten.profile.cap[1]==0x2223);
        assert(!board.cap[0] && !board.cap[1] && !board.cmd && !board.latch && board.source==0x80);
        uint64_t header[16]{};
        atten.encode(header,1);
        assert((header[5]>>48)==mv);
        for (unsigned i=0;i<=69;++i) experiment(cal,atten,i,selected==mv);
    }
    if (!report) {
        const auto bands=withBands(cal);
        for (unsigned band:{20u,175u,300u}) for (unsigned mv:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u}) {
            if (band==20 && mv>=1000) continue;
            AnalogBus board;
            board.spanMV=mv;
            board.bandMHz=band;
            const auto key=pxieTomicLivePreset(mv,band);
            analog::Sweep measured;
            analog::Qualify<AnalogBus,AnalogBus>(&board,7,board,measured,&board.available).run(&bands,key);
            assert(measured.ok() && measured.profile.key()==key && !board.cmd && !board.latch);
            assert(!board.cap[0] && !board.cap[1] && board.source==0x80);
            uint64_t header[16]{};
            measured.encode(header,1);
            assert((header[5]>>48)==key);
            for (unsigned i=0;i<=69;++i) experiment(bands,measured,i,false);
        }
    }
    for (uint64_t bad:{uint64_t(0),uint64_t(999),uint64_t(2001),uint64_t(4999),uint64_t(10001),
                       (uint64_t(1)<<32)+10000u,UINT64_MAX}) {
        AnalogBus stop;
        analog::Sweep rejected;
        analog::Qualify<AnalogBus,AnalogBus>(&stop,7,stop,rejected,&stop.available).run(&cal,bad);
        assert(!rejected.ok() && !stop.access && !stop.writes && !stop.cmd && !stop.sent);
    }
    for (uint64_t i:{uint64_t(65536+33),(uint64_t(1)<<32)+36,UINT64_MAX}) experiment(cal,sweep,i,report);
    PXIeTomicPlan p{};
    for (unsigned r:{0u,2001u,4999u,10001u}) {
        assert(!pxieTomicEdgePlanForRange(cal.image,sizeof cal.image,33,20,r,&p));
    }
    assert(!pxieTomicEdgePlanForRange(cal.image,sizeof cal.image,33,0,10000,&p));
    assert(!pxieTomicEdgeChoice(1,nullptr) && !pxieTomicEdgePlan(cal.image,sizeof cal.image,1,nullptr));
    assert(!pxieTomicEdgePlan(nullptr,sizeof cal.image,1,&p) && !pxieTomicEdgePlan(cal.image,42,33,&p));
    assert(pxieTomicEdgePlanForFilter(cal.image,sizeof cal.image,65,0,&p) && p.bandMHz==300 && p.offsetDAC==32933);
    assert(!pxieTomicEdgePlanForFilter(cal.image,sizeof cal.image,65,175,&p));
    assert(pxieTomicEdgePlan(cal.image,sizeof cal.image,65,&p) && p.bandMHz==20 && p.offsetDAC==32733);
    // Zero level alone must not authorize the largest requested level.
    uint32_t high=3000;
    std::memcpy(cal.image+p.keys.highMid,&high,4);
    assert(pxieTomicEdgePlan(cal.image,sizeof cal.image,33,&p));
    assert(!pxieTomicEdgePlan(cal.image,sizeof cal.image,65,&p));
    if (!report) std::puts("Full-rate trigger: 30 presets, 1392 routed levels, calibrated DAC order and invalid selections passed");
}

