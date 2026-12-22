#include "../Shared/Headers/TriggerBarrier.h"
#include <cassert>
#include <cstdio>
using namespace topaz::cross;

struct Host {
    PXIeBarrier page{};
    uint64_t us=50000;
    unsigned steps=0;
    unsigned sendAt=1;
    unsigned fault=0;
    uint64_t nowUS() { return us; }
    void delayUS(unsigned delay) {
        assert(delay==200);
        us+=delay;
        if (++steps!=sendAt) return;
        switch(fault) {
        case 1: PXIeCancel(&page); break;
        case 2: __atomic_store_n(&page.released,123,__ATOMIC_RELEASE); break;
        case 3: __atomic_store_n(&page.waiting,123,__ATOMIC_RELEASE); break;
        case 4: us+=120000;break;
        case 5: break;
        default: assert(PXIeAnswer(&page,23000));
        }
    }
    bool check() {return steps<sendAt || fault!=6;}
};

int main() {
    for(unsigned step=1;step<PXIeBarrierMaxPolls;++step) {
        for(unsigned fault=0;fault<=6;++fault) {
            Host m;
            m.fault=fault;
            m.sendAt=step;
            Barrier b{&m.page};
            assert(b.fresh() && !PXIeAnswer(&m.page,23000) && !b.wait(0,m,[]{return true;}));
            assert(!b.wait(UINT64_MAX,m,[]{return true;}));
            assert(b.wait(23000,m,[&]{return m.check();})==(fault==0));
            assert(!b.fresh() && !b.wait(23000,m,[]{return true;}));
            assert(b.polls<=PXIeBarrierMaxPolls);
            if (!fault) {
                assert(b.confirmed>=50000 && b.confirmed-b.opened==step*200 && b.polls==step+1);
                assert(!PXIeAnswer(&m.page,23000));
                PXIeCancel(&m.page);assert(PXIeReleased(&m.page)==23000);
            } else assert(!b.confirmed);
        }
    }
    Host c;
    Barrier data{&c.page},none{nullptr};
    assert(!none.fresh() && !none.wait(42,c,[]{return true;}));
    PXIeCancel(&c.page);
    assert(!data.fresh() && !data.wait(23000,c,[]{return true;}));
    c.page={23000,23000};
    assert(!data.wait(23000,c,[]{return true;}));
    c.page={};
    assert(!data.wait(80000,c,[]{return true;}));
    printf("Cross barrier: %u waits, stale/early/lost answers, timeout, and duplicate releases rejected\n",
           (PXIeBarrierMaxPolls-1)*7);
}
