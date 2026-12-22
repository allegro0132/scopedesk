#include "../Driver/Tomic/TomicPairIndex.hpp"
#include <cassert>
#include <cstdio>
#include <utility>
#include <algorithm>
using Quad=topaz::analog::fullRate::CoupledBurst;
constexpr uint64_t wrap=Quad::Source::span/64;
constexpr PXIeTomicTDC bounds{68,180};
constexpr uint64_t tag(unsigned key,uint64_t value) {return (uint64_t(key)<<61)|value;}
struct Traces {
    uint64_t a[20]{},b[16]{};
    explicit Traces(unsigned code,uint64_t epoch=500000000000000000ULL,unsigned phase=0x1a7) {
        uint64_t start=10000;
        for (unsigned i=0;i<4;++i) {
            const uint64_t length=(i ? 12ull:3ull)*wrap+(i==1 || i==2 ? 16:0)-8;
            const uint64_t ref=start+length,other=start+epoch;
            const int change=int(code%5)-2;
            code/=5;
            a[5*i]=tag(2,start);
            a[5*i+1]=tag(3,ref);
            a[5*i+2]=tag(7,ref);
            a[5*i+3]=tag(5,((ref+3)<<12)+phase);
            a[5*i+4]=tag(4,length+PXIeCrossPostTicks+2);
            b[4*i]=tag(2,other);
            b[4*i+1]=tag(3,other+length+change);
            b[4*i+2]=tag(7,other+length+change);
            b[4*i+3]=tag(4,length+PXIeCrossPostTicks+2+change);
            start=ref+200000;
        }
        // A may start a new slot just before its last previous tag 4.
        std::swap(a[4],a[5]);
    }
};
static unsigned testGrid(uint64_t epoch) {
    unsigned accepted=0;
    for (unsigned code=0;code<625;++code) {
        Traces raw(code,epoch);
        int correction[4]{},lo=2,hi=-2;
        for (unsigned i=0,q=code;i<4;++i,q/=5) {
            const int x=correction[i]=int(q%5)-2;
            if (x<lo) lo=x;
            if (x>hi) hi=x;
        }
        Quad index{};
        const bool ok=index.parse(raw.a,20,bounds,raw.b,16);
        assert(ok==(hi-lo<=1) && !index.parse(raw.a,20,bounds,raw.b,16));
        assert(ok==bool(index.sender()) && ok==bool(index.receiver()));
        accepted+=ok;
        for (unsigned i=0;i<5;++i) for (unsigned j=0;j<6;++j) {
            auto d=index.gap(i,j);
            assert(d.valid()==(ok && i<j && j<4));
            if (d.valid()) {
                assert(d.a>=15000000 && d.b==d.a+correction[j]-correction[i]);
                assert(index.sender()->at(j)->tdc && !index.receiver()->at(j)->tdc);
            }
        }
    }
    return accepted;
}
static void checkSenderOrder() {
    for (unsigned slot=0;slot<4;++slot) {
        Traces base(312);
        std::swap(base.a[4],base.a[5]);
        unsigned ids[]={0,1,2,3,4},ordinary=0,internal=0;
        do {
            auto trace=base;
            for (unsigned k=0;k<5;++k) trace.a[5*slot+k]=base.a[5*slot+ids[k]];
            Quad old{},current{};
            const bool before=old.parse(trace.a,20,bounds,trace.b,16);
            const bool after=current.parse<true>(trace.a,20,bounds,trace.b,16);
            assert(!before || after);
            ordinary+=before;internal+=after;
            if (after) {
                for (unsigned i=0;i<4;++i) {
                    auto *row=current.sender()->at(i);
                    assert(row && row->reference==(base.a[5*i+1]&((1ull<<61)-1)));
                }
                std::swap(trace.b[4*slot+1],trace.b[4*slot+2]);
                Quad changed{};
                assert(!changed.parse<true>(trace.a,20,bounds,trace.b,16));
            }
        } while (std::next_permutation(ids,ids+5));
        assert(ordinary==6 && internal==10);
    }
}
int main() {
    checkSenderOrder();
    assert(testGrid(0)==61 && testGrid((1ull<<61)-100000000)==61);
    for (unsigned i=0;i<36;++i) {
        Traces raw(312);
        (i<20 ? raw.a[i]:raw.b[i-20])=0;
        Quad bad{};
        assert(!bad.parse(raw.a,20,bounds,raw.b,16));
        assert(!bad.sender() && !bad.receiver() && !bad.gap(0,1).valid());
    }
    for (unsigned i=0;i<4;++i) {
        Traces r(312);
        Quad bad{};
        r.b[4*i+1]=r.a[5*i+3];
        assert(!bad.parse(r.a,20,bounds,r.b,16));
    }
    Traces r(312);
    Quad bad{},zero{},truncated{},stale{};
    assert(!zero.parse(nullptr,20,bounds,r.b,16) && !truncated.parse(r.a,19,bounds,r.b,16) &&
           !stale.parse(r.a,20,bounds,r.b,15) && !bad.parse(r.a,20,{},r.b,16));
    std::puts("Four common references: all six spacings, 1250 phase patterns, 44 invalid event journals");
}
