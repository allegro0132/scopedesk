// Run the actual arm, step, event and release logic against a virtual bus.
// --image consumes only numeric calibration data. Nothing here opens a device.
#include "burst_bus.hpp"
#include "grid_front.hpp"
#include <cstdio>
#include <type_traits>

template<unsigned N>
static bool run(const AnalogCal &cal,const analog::Sweep &s,unsigned k,bool emit) {
    const auto &cfg=s.profile;
    const unsigned mv=cfg.rangeMV;
    const int bound=mv<=100 ? 0 : mv==200 ? 5 : mv==500 ? 20 : 40;
    const auto id=k ? k-1:0;
    const auto input=id%2;
    const bool rising=id%4<2;
    const int level=5*(int(id/4)-8);
    const bool allowed=k>=1 && k<=68 && level>=-bound && level<=bound;
    auto owner=std::make_unique<StepsBus<N>>(input);
    auto &bus=*owner;
    auto &wire=bus.board;
    wire.spanMV=mv;
    wire.bandMHz=cfg.bandMHz;
    wire.channel=input;
    wire.rising=rising;
    for (unsigned i=0;i<2;++i) wire.zeroCode[i]=cfg.bias[i][analog::center];
    auto reader=std::make_unique<burst::TrainSession<N>>();
    unsigned released=0;
    assert(burst::matches(cfg,k)==allowed);
    auto wrong=cfg;
    wrong.acMask=1;
    assert(!burst::matches(wrong,k));
    wrong=cfg; wrong.loadMask=2;
    assert(!burst::matches(wrong,k));
    wrong=cfg; wrong.otherPreset=mv==1000 ? 2000:1000;
    assert(!burst::matches(wrong,k) && !burst::matches(cfg,(1ull<<32)+k));
    bool ok=reader->acquire(&bus,7,bus,&wire.available,&cal,&s,k,bus,
        [&](auto *b,const auto &){assert(b==&bus && !b->cmd); ++released;});
    assert(released==1 && ok==allowed && reader->ready()==allowed && !bus.cmd && !wire.pulses);
    if (!ok) {
        assert(!wire.access && !wire.writes && !wire.armed && !bus.io && !bus.writes &&
               !bus.masters && !bus.grants && !bus.startedOnce && wire.serial.empty());
        return false;
    }
    uint64_t words[burst::TrainReport<N>::wordCount]{};
    const auto &report=reader->outcome();
    assert(report.encode(words,456) && report.edge.channel==input && report.edge.rising==rising &&
           report.request()==k && (words[2]>>32)==cfg.key() && report.outputs==N+2);
    assert((words[15]>>56)==uint8_t(level) && ((words[15]>>48)&255)==1);
    assert(bus.masters==1 && wire.armed==1 && wire.records==N && wire.steps==5*N-3 &&
           bus.confirm==2 && bus.grants==1 && bus.startedOnce && bus.stoppedOnce);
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
    const auto finish=rising ? analog::up:analog::down;
    unsigned optional=0;
    for (const auto &channel:cfg.bias)
        optional+=(channel[analog::center]!=0x8000)+(channel[finish]!=0x8000);
    assert(bias.size()==9+5*(N-2)+optional);
    if (emit) {
        std::printf("%u %u %u %u %u %u %d %u %u",N,mv,cfg.bandMHz,k,input,unsigned(rising),level,
                    thresholds[0],thresholds[1]);
        for (auto code:bias) std::printf(" %u",code);
        std::printf(" |");
        for (auto w:words) std::printf(" %llx",static_cast<unsigned long long>(w));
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
                auto trial=[&](auto depth) {
                    if (run<decltype(depth)::value>(cal,s,key,emit)) ++passed; else ++rejected;
                };
                trial(std::integral_constant<unsigned,4>{});
                trial(std::integral_constant<unsigned,8>{});
                trial(std::integral_constant<unsigned,16>{});
            }
        }
    }
    assert(passed==4176 && rejected==2124);
    if (!emit) std::puts("Local steps: 30 profiles, 4176 trains of 4/8/16 references and 2124 rejections without I/O");
}
