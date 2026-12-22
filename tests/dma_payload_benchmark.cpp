// Standalone CPU-only experiment. Build with the same -O2 as the dext.
// No device access, simulated ADC words, no files. All times are us/window.
#include <algorithm>
#include <array>
#include <cassert>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <type_traits>
#include <vector>
#include "../Driver/DMA/DMAPayload.hpp"
#include "../Shared/Headers/TopazAPI.h"
#ifdef NDEBUG
#error The benchmark also checks that the two implementations agree.
#endif

namespace cpu=topaz::dma::payload;
using Clock=std::chrono::steady_clock;
static constexpr unsigned page=16384,header=512;
using Link=uint8_t[page];
using Header=uint8_t[header];

// Prior CPU path, kept independent of the candidate.
namespace baseline {
void fill(uint8_t *p,unsigned n) {
    for (unsigned j=0;j<n;j+=8) {
        const uint64_t value=cpu::little(cpu::sentinel(j));
        std::memcpy(p+j,&value,8);
    }
}

bool guards(const uint8_t *p,unsigned begin,unsigned n,const Link (&ls)[2],const Header (&hs)[2]) {
    bool clean=true;
    for (unsigned i=0;i<2;++i)
        for (unsigned j=0;j<page;++j)
            if (ls[i][j]!=(j<header ? hs[i][j]:0)) clean=false;
    for (unsigned j=begin;j<n;++j) if (p[j]!=cpu::canary(j)) clean=false;
    return clean;
}

template<unsigned N>
unsigned copy(const uint8_t *data,uint64_t (&out)[N]) {
    bool stale=false;
    for (unsigned i=0;i<N;++i) stale|=cpu::read(data+8*i)==cpu::sentinel(8*i);
    if (stale) {
        for (unsigned i=0;i<N;++i) if (cpu::read(data+8*i)==cpu::sentinel(8*i)) return i;
        return 0;
    }
#if __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    for (unsigned i=0;i<N;++i) out[i]=cpu::read(data+8*i);
#else
    std::memcpy(out,data,sizeof out);
#endif
    return N;
}
}

template<unsigned Extent,unsigned Bytes> struct Slot {
    uint8_t fresh[Extent],input[Extent];
    Link links[2]{};
    Header headers[2]{};
    uint64_t output[Bytes/8];
    void initialize(unsigned seed) {
        baseline::fill(input,Extent);
        for (unsigned j=0;j<Bytes;j+=2) {
            unsigned lane=(j+seed)*4169;
            input[j]=uint8_t(lane<<6);
            input[j+1]=uint8_t(lane>>2);
        }
        for (unsigned i=0;i<2;++i)
            for (unsigned j=0;j<header;++j) links[i][j]=headers[i][j]=uint8_t(j+i+seed);
        std::memset(output,0,sizeof output);
    }
    template<bool fast> void prime() {
        if constexpr (fast) cpu::fill(fresh,Extent);
        else baseline::fill(fresh,Extent);
    }
    template<bool fast> bool check() {
        if constexpr (fast) {
            bool ok=cpu::guardIntact(input,Bytes,Extent);
            ok&=cpu::linkIntact<page>(links[0],headers[0]);
            ok&=cpu::linkIntact<page>(links[1],headers[1]);
            return ok;
        } else return baseline::guards(input,Bytes,Extent,links,headers);
    }
    template<bool fast> unsigned transfer() {
        if constexpr (fast) return cpu::checkedCopy(input,output);
        else return baseline::copy(input,output);
    }
    template<bool fast> void verify() {
        prime<fast>();
        assert(check<fast>() && transfer<fast>()==Bytes/8);
        assert(cpu::classify(output)==cpu::Codes::varied);
        for (unsigned j=0;j<Extent;++j) assert(fresh[j]==cpu::canary(j));
        for (unsigned j=0;j<Bytes;j+=8) assert(output[j/8]==cpu::read(input+j));
    }
};

template<class F> double duration(unsigned n,F work) {
    auto start=Clock::now();
    for (unsigned j=0;j<n;++j) {
        work(j);
        asm volatile("":::"memory");
    }
    return std::chrono::duration<double,std::micro>(Clock::now()-start).count()/n;
}

template<unsigned Extent,unsigned Bytes> void measure(bool rotate) {
    using Frame=Slot<Extent,Bytes>;
    const unsigned count=rotate ? (64u<<20)/sizeof(Frame)+1:1;
    std::vector<Frame> frames(count);
    for (unsigned j=0;j<count;++j) {
        frames[j].initialize(17*j);
        frames[j].template verify<false>();
        frames[j].template verify<true>();
    }
    auto sample=[&](const char *label,auto work) {
        std::array<double,11> old{},now{},delta{};
        unsigned n=std::max(count*2,unsigned((48u<<20)/Extent));
        auto run=[&](auto fast) {
            return duration(n,[&](unsigned j){work(fast,frames[j%count]);});
        };
        for (unsigned j=0;j<old.size();++j) {
            constexpr std::true_type next{};
            constexpr std::false_type prior{};
            if (j%2) {
                now[j]=run(next);
                old[j]=run(prior);
            } else {
                old[j]=run(prior);
                now[j]=run(next);
            }
            delta[j]=old[j]-now[j];
        }
        auto median=[](auto a){std::sort(a.begin(),a.end());return a[a.size()/2];};
        std::printf("%7u %5u %8s %8.3f %8.3f %+8.3f %2d/11\n",Bytes,count,label,
            median(old),median(now),median(delta),
            int(std::count_if(delta.begin(),delta.end(),[](double d){return d>0;})));
    };
    sample("fill",[](auto f,Frame &p){p.template prime<decltype(f)::value>();});
    sample("guards",[](auto f,Frame &p){assert(p.template check<decltype(f)::value>());});
    sample("copy",[](auto f,Frame &p){assert(p.template transfer<decltype(f)::value>()==Bytes/8);});
    sample("combined",[](auto f,Frame &p){
        // Before DMA and completed inputs use distinct storage so no device
        // transfer or simulated-data generation enters this measurement.
        p.template prime<decltype(f)::value>();
        assert(p.template check<decltype(f)::value>());
        assert(p.template transfer<decltype(f)::value>()==Bytes/8);
        assert(cpu::classify(p.output)==cpu::Codes::varied);
    });
    std::fflush(stdout);
}

int main() {
    std::puts("  bytes slots     work   old_us   new_us saved_us  wins");
    for (bool rotate : {false,true}) {
        measure<PXIeWaveBufferBytes,PXIeWaveBytes>(rotate);
        measure<PXIeWaveBufferBytes,PXIeStreamWindowBytes>(rotate);
        measure<PXIeWaveBufferBytes,PXIeDoubleWindowBytes>(rotate);
        measure<PXIeBulkBufferBytes,PXIeBulkWindowBytes>(rotate);
        measure<PXIeLargeBufferBytes,PXIeLargeWindowBytes>(rotate);
        measure<PXIeEightBufferBytes,PXIeEightWindowBytes>(rotate);
    }
}
