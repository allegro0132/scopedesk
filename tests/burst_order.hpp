#pragma once
#include <algorithm>
#include "burst_bus.hpp"

template<unsigned N> static void testOrders(const burst::TrainReport<N> &original) {
    using Report=burst::TrainReport<N>;
    using Issue=typename Report::Issue;
    using Problem=typename Report::Layout::Problem;
    auto r=original;
    auto *events=r.timing.events;
    std::swap(events[4],events[5]); // undo the bus's first boundary exchange
    assert(r.ok() && r.template ok<false>() && !r.orderGroups() && !r.orderGroup(0));
    const auto canonical=r;
    const uint64_t *first=canonical.timing.events+5;
    std::array<unsigned,5> perm{0,1,2,3,4};
    unsigned before=0,after=0;
    do {
        r=canonical;
        for (unsigned k=0;k<5;++k) events[5+k]=first[perm[k]];
        const bool ordinary=perm[0]==0 && perm[1]==1;
        const bool triplet=perm[0]==0 && perm[4]==4;
        const bool old=r.template ok<false>();
        const bool now=r.ok();
        assert(old==ordinary && now==(ordinary || triplet));
        before+=old;
        after+=now;
        if (triplet) {
            for (unsigned edges=1;edges<4;++edges) {
                auto exchanged=r;
                auto *x=exchanged.timing.events;
                if (edges&1) std::swap(x[4],x[5]);
                if (edges&2) std::swap(x[9],x[10]);
                assert(exchanged.ok() && exchanged.template ok<false>()==ordinary);
                x[6]^=1ull<<61;
                assert(!exchanged.ok());
            }
        }
    } while (std::next_permutation(perm.begin(),perm.end()));
    assert(before==6 && after==10);
    r=canonical;
    std::swap(events[6],events[9]); // early stop, not a phase or mirror
    r.rejected=r.inspect();
    assert(!r.ok() && r.rejected.issue==Issue::index && r.rejected.index==6 &&
           r.rejected.record.kind==Problem::order && r.orderGroups()==N/2);
    for (unsigned i=0;i<5*N;++i) {
        const auto packed=r.orderGroup(i/10);
        assert((packed>>30)==0 && ((packed>>(3*(i%10)))&7)==(events[i]>>61));
    }
    assert(!r.orderGroup(N/2) && !r.orderGroup(~0u));
    --r.timing.changed;
    assert(!r.orderGroups() && !r.orderGroup(0));
    std::printf("Event order: %u steps, 6/120 original, 10/120 local, 18 staggered, rejected tags round trip\n",N);
}
