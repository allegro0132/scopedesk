// Use the divided-record state machine on the virtual backplane. The
// timing and FIFO responses are synthetic even with a board-specific table.
#include "edge_events_bus.hpp"
#include "grid_front.hpp"
#include <cstdio>

static bool transfer(const AnalogCal &cal,const analog::Sweep &s,unsigned k,bool emit) {
    const auto &cfg=s.profile;
    const unsigned mv=cfg.rangeMV;
    const int bound=mv<=100 ? 0 : mv==200 ? 5 : mv==500 ? 20 : 40;
    const auto id=k ? k-1:0;
    const auto input=id%2;
    const bool rising=id%4<2;
    const int level=5*(int(id/4)-8);
    const bool allowed=k>=1 && k<=68 && level>=-bound && level<=bound;
    EdgeBus bus(false);
    auto &wire=bus.board;
    wire.spanMV=mv;
    wire.bandMHz=cfg.bandMHz;
    wire.channel=input;
    wire.rising=rising;
    for (unsigned i=0;i<2;++i) wire.zeroCode[i]=cfg.bias[i][analog::center];
    using Runner=analog::EdgeTransfer<EdgeBus,EdgeBus>;
    analog::Edge report;
    Runner::Observer observer(&bus,7,bus,report,&wire.available);
    Runner reader(observer);
    const analog::FullTrigger request(k);
    reader.run(&cal,&s,request,bus);
    analog::EdgeIndex index;
    assert(!bus.cmd && !wire.pulses);
    assert(analog::edgeWindows(report,reader,request,index)==allowed);
    if (!allowed) {
        assert(!wire.access && !wire.writes && !wire.armed && !bus.io && !bus.writes &&
               !bus.grants && !bus.startedOnce && wire.serial.empty());
        return false;
    }
    assert(report.ok() && report.channel==input && report.rising==rising && report.selection==k);
    unsigned offsets=0,compensations=0;
    for (const auto i:{0,1}) {
        offsets+=(cfg.bias[i][analog::center]!=0x8000);
        offsets+=(cfg.bias[i][rising ? analog::up:analog::down]!=0x8000);
        if (cfg.cap[i]) compensations+=2;
    }
    assert(wire.armed==1 && wire.records==2 && wire.steps==7 && wire.commands==48+offsets+compensations &&
           bus.confirm==2 && bus.grants==1 && bus.startedOnce && bus.stoppedOnce);
    assert(index.slots[0].first==30975 && index.slots[1].first==31618);
    PXIeTomicPlan p{};
    assert(pxieTomicEdgePlanForRange(cal.image,sizeof cal.image,k,cfg.filterMHz(),mv,&p));
    std::vector<unsigned> thresholds,source,bias;
    for (const auto &op:wire.serial) {
        if (op.first==0x06561701) thresholds.push_back(op.second);
        if (op.first==0x02520701) source.push_back(op.second);
        if (op.first==0x065a1701) bias.push_back(op.second);
    }
    assert((source==std::vector<unsigned>{0xa0,0xa0,0xa0,0xa1+input,0x80}));
    assert((thresholds==std::vector<unsigned>{0x180000+(p.highDAC<<4),0x190000+(p.lowDAC<<4),0x180000,0x190000}));
    assert(bias.size()==9+offsets);
    if (emit) {
        std::printf("%u %u %u %u %u %d %u %u",mv,cfg.bandMHz,k,input,unsigned(rising),level,
                    thresholds[0],thresholds[1]);
        for (auto code:bias) std::printf(" %u",code);
        std::putchar('\n');
    }
    return true;
}

int main(int argc,char **argv) {
    const bool emit=argc==2 && !std::strcmp(argv[1],"--image");
    assert(emit || argc==1);
    const auto synthetic=withBands(tableFixture());
    auto cal=synthetic;
    if (emit) {
        assert(std::fread(cal.image,1,sizeof cal.image,stdin)==sizeof cal.image);
        assert(std::getc(stdin)==EOF && !std::ferror(stdin));
        resealModel(cal);
    }
    unsigned passed=0,rejected=0;
    for (unsigned mv:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u}) {
        for (unsigned band:{20u,175u,300u}) {
            const auto preset=pxieTomicLivePreset(mv,band);
            TableBus board;
            board.spanMV=mv;
            board.bandMHz=band;
            assert(board.plan.resolve(cal,true,preset));
            analog::Sweep s;
            analog::Qualify<TableBus,TableBus>(&board,7,board,s,&board.available).run(&cal,preset);
            assert(!board.cmd && !board.latch && !board.cap[0] && !board.cap[1]);
            assert(s.ok() && s.profile.key()==preset);
            for (unsigned key=0;key<=69;++key) {
                if (transfer(cal,s,key,emit)) ++passed; else ++rejected;
            }
        }
    }
    assert(passed==1392 && rejected==708);
    if (!emit) std::puts("Divided edge grid: 30 profiles, 1392 paired records and 708 rejections without I/O");
}
