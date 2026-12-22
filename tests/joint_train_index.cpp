#include "../Driver/Tomic/TomicPairIndex.hpp"
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <type_traits>
#include <utility>

// Two independent timestamp epochs. A alone has a fine conversion.
// Long waits can wind through 32 or 64 slots' worth of byte clocks.
namespace {
namespace rate=topaz::analog::fullRate;
constexpr PXIeTomicTDC limits{73,171};
constexpr uint64_t tag(unsigned k,uint64_t x) {return (uint64_t(k)<<61)|x;}
template<unsigned N> struct Journal {
    using Train=rate::CoupledTrain<N>;
    uint64_t a[5*N]{},b[4*N]{};

    Journal(unsigned mask=0,uint64_t epoch=500000000000000000ULL) {
        uint64_t start=7100099;
        for (unsigned i=0;i<N;++i) {
            const uint64_t delta=(i ? 26214400:5242880)-8+16*(i%3);
            const uint64_t ref=start+delta,phase=(((11*i+1)&15)<<8)|((42+29*i)&255);
            const uint64_t fine=((ref+3)<<12)|phase;
            const uint64_t extra=(mask>>i)&1;
            a[i*5]=tag(2,start);
            a[i*5+1]=tag(3,ref);
            a[i*5+2]=tag(7,ref);
            a[i*5+3]=tag(5,fine);
            a[i*5+4]=tag(4,delta+PXIeCrossPostTicks+1);
            if (i%3==1) std::swap(a[i*5+1],a[i*5+3]);
            if (i%3==2) std::swap(a[i*5+1],a[i*5+2]);
            if (i%2) std::swap(a[i*5-1],a[i*5]);
            b[i*4]=tag(2,start+epoch);
            b[i*4+1]=tag(3,ref+epoch+extra);
            b[i*4+2]=tag(7,ref+epoch+extra);
            b[i*4+3]=tag(4,delta+PXIeCrossPostTicks+1+extra);
            start=ref+200000;
        }
    }
    bool run(Train &t) const {return t.parse(a,5*N,limits,b,4*N);}
    void reject() const {
        Train t;
        assert(!run(t) && !t.sender() && !t.receiver());
        assert(!Journal().run(t));
    }
    void shift(unsigned i,int change) {
        for (unsigned k:{1u,2u,3u}) b[4*i+k]+=change;
    }
};

template<unsigned N> void exercise() {
    using J=Journal<N>;
    using Train=typename J::Train;
    constexpr unsigned span=Train::Source::span;
    unsigned attempts=0;
    for (unsigned q=0;q<256;++q) {
        unsigned mask=q|((q*101%256)<<8);
        J raw(mask,q%2 ? 500000000000000000ULL:113);
        Train t;
        assert(raw.run(t) && !raw.run(t) && t.sender() && t.receiver());
        for (unsigned i=0;i<N;++i) {
            assert(!t.gap(i,i).valid() && !t.gap(i,N).valid());
            for (unsigned j=i+1;j<N;++j) {
                auto g=t.gap(i,j);
                assert(g.valid() && !t.gap(j,i).valid());
                assert(g.a+((mask>>j)&1)==g.b+((mask>>i)&1));
            }
            if (q==0) {
                auto local=[](auto *endpoint,unsigned index) {
                    for (unsigned w=0;w<689;++w) {
                        using Index=std::remove_reference_t<decltype(*endpoint)>;
                        typename Index::Location at{};
                        assert(endpoint->locate(index,w,0,at));
                        assert(at.lower==index*span && at.upper==(index+1)*span);
                        assert(at.seek>=at.lower && at.seek<=at.upper-at.length);
                        if (endpoint->locate(index,w,1,at))
                            assert(at.seek>=at.lower && at.seek<=at.upper-at.length);
                    }
                };
                local(t.sender(),i);
                local(t.receiver(),i);
            }
        }
        ++attempts;
    }
    J raw;
    typename Train::Sink ordinary;
    assert(!ordinary.parse(raw.b,4*N));
    Train origin,shortA,shortB,invalidTDC;
    assert(!origin.parse(raw.a,5*N,limits,raw.b,4*N,{1}));
    assert(!shortA.parse(raw.a,5*N-1,limits,raw.b,4*N));
    assert(!shortB.parse(raw.a,5*N,limits,raw.b,4*N-1));
    assert(!invalidTDC.parse(raw.a,5*N,{73,73},raw.b,4*N));
    unsigned rejected=5;
    for (unsigned i=0;i<N;++i) {
        J drift,mirror,early,late,limit;
        drift.shift(i,2);
        drift.reject();
        mirror.b[4*i+2]^=1;
        mirror.reject();
        early.b[4*i+3]-=2;
        early.reject();
        late.b[4*i+3]+=8;
        late.reject();
        // Preserve both reference epochs but move the corresponding start out of bounds.
        limit.b[4*i]=tag(2,(limit.b[4*i+1]&((1ull<<61)-1))-PXIeBurstMaxTicks-1);
        limit.b[4*i+3]=tag(4,PXIeBurstMaxTicks+1+PXIeCrossPostTicks);
        limit.reject();
        rejected+=5;
    }
    // An adjacent-only comparison would admit this two-tick accumulated drift.
    for (unsigned i=1;i<N-1;++i) {
        J x;
        for (unsigned j=i;j<N;++j) x.shift(j,j==i ? 1:2);
        x.reject();
        ++rejected;
    }
    std::printf("%u common references: %u spacings, %u trains, %u rejections\n",
                N,N*(N-1)/2,attempts,rejected);
}
}
int main() {
    exercise<8>();
    exercise<16>();
}
