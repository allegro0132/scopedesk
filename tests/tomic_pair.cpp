#include "../Driver/Tomic/TomicPairIndex.hpp"
#include <algorithm>
#include <array>
#include <cassert>
#include <cstdlib>
#include <iostream>
#include <string>

using namespace topaz::analog::fullRate;
using Analog=std::array<uint64_t,10>;
using Digital=std::array<uint64_t,8>;
constexpr uint64_t tickSlot=slot/64;
constexpr uint64_t tag(unsigned type,uint64_t x) {return (uint64_t(type)<<61)|x;}

static Digital backplane(uint64_t d0,uint64_t d1,uint64_t gap,uint64_t margin=2) {
    constexpr uint64_t t=uint64_t(1)<<56; // different clock origin
    Digital out{};
    for (unsigned i=0;i<2;++i) {
        const uint64_t d=i ? d1:d0,r=t+(i ? gap:0);
        out[4*i]=tag(2,r-d);
        out[4*i+1]=tag(3,r);
        out[4*i+2]=tag(7,r);
        out[4*i+3]=tag(4,d+PXIeCrossPostTicks+margin);
    }
    return out;
}

static unsigned checkPlan(const Record &r) {
    Request req{};
    unsigned parts=0,retained=0;
    for (unsigned i=0;i<=count;++i) {
        assert(i ? r.window(i-1,req) : r.anchor(req));
        const uint64_t logical=i ? r.seek(i-1):r.base()+width*(pre-1024);
        const unsigned size=i ? longSize:shortSize;
        const unsigned off=unsigned(logical%slot);
        assert(req.logical==logical && req.parts==1+unsigned(off+size>slot));
        assert(req.length==size);
        unsigned added=0;
        for (unsigned j=0;j<req.parts;++j) {
            const auto &p=req.read[j];
            assert(p.seek<=slot-size && p.seek%align==0 && p.skip+p.keep<=size);
            assert(p.seek+p.skip==(off+added)%slot);
            const auto begin=logical+added-p.skip;
            assert(begin+size<=r.written && r.written-begin<=slot);
            added+=p.keep;
            ++parts;
        }
        assert(added==size);
        if (i) {
            assert(logical+r.skip(i-1)==width*r.first+retained);
            retained+=r.keep(i-1);
        }
    }
    assert(retained==bytes);
    return parts;
}

static void limits() {
    // The analog stop can reach the timestamp FIFO after the next start.
    constexpr uint64_t d0=2*tickSlot-1,d1=8*tickSlot+2;
    constexpr uint64_t t=d0+17,gap=d1+PXIeCrossPostTicks+1000,u=t+gap;
    const Analog a{tag(2,17),tag(3,t),tag(7,t),tag(5,((t-19)<<12)|0x971),
                   tag(2,u-d1),tag(4,d0+170003),tag(3,u),tag(7,u),
                   tag(5,((u+2)<<12)|0x261),tag(4,d1+170001)};
    const auto b=backplane(d0,d1,gap);
    CoupledIndex pair{};
    auto valid=[&](const Analog &aa,const Digital &bb) {
        return pair.parse(aa.data(),10,{78,166},bb.data(),8);
    };
    assert(!pair.sameSpacing() && valid(a,b) && pair.sameSpacing());
    assert(pair.source.record[0].first==d0*8+4-pre);
    assert(pair.receiver.slots.record[0].first==d0*8-pre);
    assert(pair.source.record[1].first==d1*8-pre);
    for (int delta:{1,-1,2,-2}) {
        assert(valid(a,backplane(d0,d1,gap+delta))==(std::abs(delta)==1));
        assert(!pair.sameSpacing());
    }
    assert(valid(a,b));
    for (unsigned i=0;i<8;++i) {
        auto q=b;
        q[i]=0;
        assert(!valid(a,q));
        q[i]=b[i]^(1ULL<<61);
        assert(!valid(a,q));
        q[i]=tag(b[i]>>61,(1ULL<<61)-1);
        assert(!valid(a,q));
    }
    for (unsigned i=0;i<10;++i) {
        auto q=a;
        q[i]=0;
        assert(!valid(q,b));
    }
    assert(!pair.parse(a.data(),9,{78,166},b.data(),8));
    assert(!pair.parse(a.data(),10,{78,166},nullptr,8));
    assert(!pair.parse(a.data(),10,{78,166},b.data(),9));
    assert(!valid(a,backplane(d0,d1+1001,gap)));
    assert(!valid(a,backplane(PXIeCrossPreTicks-1,d1,gap)));
    assert(!valid(a,backplane(tickSlot*16+1,d1,gap)));
    assert(!valid(a,backplane(d0,d1,gap,9)));
    assert(!valid(a,backplane(d0,d1,gap,UINT64_MAX)));
    assert(pair.sameSpacing() && pair.receiver.slots.record[0].reference==(uint64_t(1)<<56));
    assert(valid(a,backplane(PXIeCrossPreTicks,d1,gap,8)));
    assert(valid(a,backplane(16*tickSlot,d1,gap,0)));
    unsigned splits=0;
    for (unsigned lap=1;lap<=15;++lap) {
        for (int i:{-170002,-170001,-1,0,1,2047,159999,160000}) {
            const uint64_t wait=lap*tickSlot+i;
            assert(valid(a,backplane(wait,d1,gap)));
            const auto &r=pair.receiver.slots.record[0];
            assert(!r.tdc && r.first==wait*8-pre);
            splits+=checkPlan(r)-count-1;
        }
    }
    assert(splits>60);
    std::cout << "Analog and digital reference windows: 120 wrap cases, "
              << splits << " splits, independent phases and rejected mismatches passed\n";
}

int main(int argc,char **argv) {
    if (argc==1) {
        limits();
        return 0;
    }
    if (argc!=2 || std::string(argv[1])!="--offline") return 2;
    PXIeTomicTDC t{};
    unsigned runs=0;
    while (std::cin>>t.minCode>>t.maxCode) {
        Analog a{};
        Digital b{};
        for (auto &w:a) if (!(std::cin>>w)) return 2;
        for (auto &w:b) if (!(std::cin>>w)) return 2;
        CoupledIndex index{};
        if (!index.parse(a.data(),10,t,b.data(),8)) {
            std::cout<<"rejected\n";
        } else {
            std::cout<<index.sourceInterval<<' '<<index.receiverInterval;
            for (auto p:{&index.source,&index.receiver.slots}) {
                for (const auto &r:p->record)
                    std::cout<<' '<<r.first<<' '<<r.written<<' '<<checkPlan(r);
            }
            std::cout<<'\n';
        }
        ++runs;
    }
    return runs && std::cin.eof() ? 0:2;
}
