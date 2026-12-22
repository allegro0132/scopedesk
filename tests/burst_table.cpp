// Feed only the redacted numeric blocks from one verified session.
// All register I/O and TDC events in this executable are synthetic.
#include "burst_bus.hpp"
#include "band_fixture.hpp"
#include <cstdio>
#include <type_traits>

int main() {
    auto cal=tableFixture();
    assert(std::fread(cal.image,1,sizeof cal.image,stdin)==sizeof cal.image && std::fgetc(stdin)==EOF);
    resealModel(cal);
    AnalogBus prep;
    analog::Sweep sweep;
    analog::Qualify<AnalogBus,AnalogBus>(&prep,7,prep,sweep,&prep.available).run(&cal);
    assert(sweep.ok() && sweep.profile.key()==1000);
    auto suite=[&](auto count) {
        constexpr unsigned N=decltype(count)::value;
        for (unsigned key=1;key<=68;++key) {
            const unsigned selector=(key-1)%4;
            auto bus=std::make_unique<StepsBus<N>>(selector&1);
            bus->board.rising=selector<2;
            auto s=std::make_unique<burst::TrainSession<N>>();
            unsigned released=0;
            assert(s->acquire(bus.get(),7,*bus,&bus->board.available,&cal,&sweep,key,*bus,
                [&](auto *b,const auto &){assert(b==bus.get() && !b->cmd);++released;}));
            uint64_t words[burst::TrainReport<N>::wordCount]={};
            const auto &o=s->outcome();
            assert(o.encode(words,456) && s->ready() && o.edge.channel==(selector&1) &&
                   o.edge.rising==(selector<2) && o.request()==key && !bus->cmd && released==1 &&
                   !bus->board.pulses && bus->board.armed==1 && bus->masters==1);
            assert(std::fwrite(words,1,sizeof words,stdout)==sizeof words);
        }
    };
    suite(std::integral_constant<unsigned,4>{});
    suite(std::integral_constant<unsigned,8>{});
    suite(std::integral_constant<unsigned,16>{});
}
