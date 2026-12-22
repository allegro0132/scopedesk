#include "edge_bus.hpp"
#include <memory>

// No deployment or controller commands. Each case is a virtual board with
// measured SPI transactions, including the two returns to startup settings.
int main(int argc,char **argv) {
    assert(argc==1 || (argc==2 && std::strcmp(argv[1],"--wire")==0));
    unsigned cases=0,negative=0;
    for (unsigned mask=0;mask<=3;++mask) for (unsigned a:{0u,1u,32767u,65535u})
        for (unsigned b:{0u,1u,32768u,65535u}) {
            const auto cal=withCaps(tableFixture(),mask,a,b);
            auto q=std::make_unique<AnalogBus>();
            analog::Sweep sweep;
            analog::Qualify<AnalogBus,AnalogBus>(q.get(),7,*q,sweep,&q->available).run(&cal);
            assert(sweep.ok() && !q->cmd && !q->latch && !q->cap[0] && !q->cap[1]);
            assert(sweep.profile.cap[0]==a && sweep.profile.cap[1]==b);
            int expected=78+4*((a!=0)+(b!=0)-__builtin_popcount(mask));
            assert(int(sweep.serialWrites)==expected && int(sweep.control.writes)==expected+2);
            uint64_t words[16]{};
            sweep.encode(words,456);
            assert((words[12]>>48)==a && (words[13]>>48)==b);
            if (argc==2) {
                std::printf("%u %u %u",mask,a,b);
                for (const auto &op:q->wire) std::printf(" %u %u",op.first,op.second);
                std::puts("");
            }
            for (bool second:{false,true}) {
                auto s=std::make_unique<InputBus>(second);
                analog::Edge edge;
                analog::Detect<InputBus,InputBus>(s.get(),7,*s,edge,&s->available).run(&cal,&sweep,second);
                assert(edge.ok() && s->records==2 && s->steps==7 && !s->cmd && !s->cap[0] && !s->cap[1]);
                assert(int(edge.serialWrites)==121+4*((a!=0)+(b!=0))-2*__builtin_popcount(mask));
                edge.meta(words,456+second);
                assert(((words[5]>>16)&65535)==a && words[5]>>48==b);
                std::vector<unsigned> actual,wanted;
                for (auto op:s->serial) if (op.first==0x060e1701) actual.push_back(op.second);
                if (a) wanted.push_back(0x180000+a);
                if (b) wanted.push_back(0x190000+b);
                if (a) wanted.push_back(0x180000);
                if (b) wanted.push_back(0x190000);
                assert(wanted==actual);
                {
                    auto revised=withCaps(cal,mask,a^1u,b);
                    auto bad=std::make_unique<InputBus>(second);
                    analog::Edge stale;
                    analog::Detect<InputBus,InputBus>(bad.get(),7,*bad,stale,&bad->available).run(&revised,&sweep,second);
                    assert(!stale.ok() && stale.control.error==rec::Error::context && !bad->access && !bad->cfg);
                    ++negative;
                }
                if (!mask && a==65535 && b==65535) for (unsigned i=1;i<=s->ready;++i) {
                    auto bad=std::make_unique<InputBus>(second);
                    bad->blocked=i;
                    analog::Edge rejected;
                    analog::Detect<InputBus,InputBus>(bad.get(),7,*bad,rejected,&bad->available).run(&cal,&sweep,second);
                    assert(!rejected.ok() && rejected.control.error!=rec::Error::none && !bad->cmd);
                    ++negative;
                }
            }
            if (!mask && a==1 && b==1) for (unsigned i=1;i<=q->serialReads;++i) {
                auto bad=std::make_unique<AnalogBus>();
                bad->failReady=i;
                analog::Sweep rejected;
                analog::Qualify<AnalogBus,AnalogBus>(bad.get(),7,*bad,rejected,&bad->available).run(&cal);
                assert(!rejected.ok() && rejected.control.error!=rec::Error::none && !bad->cmd);
                ++negative;
            }
            ++cases;
        }
    for (unsigned i=0;i<4;++i) {
        auto cal=withCaps(tableFixture(),0,i==0?65536:1,i==1?UINT32_MAX:2);
        if (i>=2) cal.image[692+12*(i-2)]^=1;
        auto q=std::make_unique<AnalogBus>();
        analog::Sweep rejected;
        analog::Qualify<AnalogBus,AnalogBus>(q.get(),7,*q,rejected,&q->available).run(&cal);
        assert(!rejected.ok() && !q->cmd && !q->access && !q->cfg && !q->sent);
        ++negative;
    }
    if (argc==1) std::printf("Capacitors: %u sweeps, %u hardware-edge simulations, %u serial or table faults passed\n",
                             cases,cases*2,negative);
}
