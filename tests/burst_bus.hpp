#pragma once
#include "edge_fast_bus.hpp"
#include "../Driver/Tomic/TomicEdgeBurst.hpp"
#include <array>

namespace burst=topaz::analog::burst;

// Simulate a stepped run with time counters spanning many complete
// turns. The final reference is close to a slot boundary.
template<unsigned N> struct StepsBus:EdgeBus {
    static_assert(N==4 || N==8 || N==16);
    unsigned problem=0,observations=0;
    unsigned masters=0;
    bool mixedTriplets=false;
    // Keep the same absolute time between steps, regardless of
    // the memory allocated per segment. 12, 24 or 48 complete turns.
    static constexpr unsigned wrap=burst::Layout::span/64;
    explicit StepsBus(bool second):EdgeBus(second) {
        board.expectedSlots=N;
        board.burstChecks=true;
        board.crossMode=true;
        board.ringMode=false;
        num=5*N;
        extent=topaz::dma::EventBatch<N>::extent;
    }
    void ConfigurationWrite16(unsigned a,uint16_t v) {
        if (v==6) {
            assert(!grants && confirm==2 && observations==6*N-3 && board.steps==5*N-3 && !masters);
            ++masters;
        }
        EdgeBus::ConfigurationWrite16(a,v);
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        EdgeBus::MemoryRead32(b,a,v);
        if (*v==UINT32_MAX || board.gone) return;
        if (a==trig::rx) *v=board.selected ? (board.reg(0x20e00)==analog::analogClock ? 0x46:0x3c076):2;
        if (a==0x20a34 && problem==4 && board.records==1) *v=1;
        if (!board.arm || board.records==N) return;
        if (a==0x2109c) {
            constexpr unsigned first[]={10581184,34051712,345778624};
            constexpr unsigned next[]={305241728,328686656,648839744,963281600,1275143360,1595590848};
            unsigned i=observations++;
            *v=i<3 ? first[i]:next[(i-3)%6];
            if (i==2 && problem==1) *v=3000000;
            if (i==2 && problem==2) *v=940000000;
            if (i==6 && problem==3) ++*v;
            if (i==14 && problem==5) *v=2147483648u;
            if (i==9 && problem==6) time+=burst::Limits<N>::armUS;
            if (i==8 && problem==7) *v=1950000000;
        }
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        if (a!=0x26810) {EdgeBus::MemoryWrite32(b,a,v);return;}
        assert(cmd==6 && prepared==3 && board.arm && board.latched && board.records==N &&
               masters==1 && confirm==2 && !reg(a) && enabled && v==40*N+8 && ++grants==1);
        std::array<uint64_t,5*N+1> words{};
        uint64_t start=10000;
        for (unsigned k=0;k<N;++k) {
            const uint64_t dt=k==0 ? 3ull*wrap-8:k==N-1 ? 12ull*wrap-8:12ull*wrap+16;
            auto ref=start+dt;
            words[5*k]=(2ull<<61)|start;
            words[5*k+1]=(3ull<<61)|ref;
            words[5*k+2]=(7ull<<61)|ref;
            words[5*k+3]=(5ull<<61)|((ref+3)*4096+0xac);
            words[5*k+4]=(4ull<<61)|(dt+170002);
            start=ref+200000;
        }
        if (mixedTriplets) {
            // Interleave only complete triplets. Preserve which reference,
            // TDC and mirror belong to each slot.
            for (unsigned k=1;k<N;++k) {
                const auto i=5*k+1;
                if (k%2) std::swap(words[i],words[i+2]);
                else std::swap(words[i],words[i+1]);
            }
        }
        std::swap(words[4],words[5]);
        unsigned n=5*N;
        if (problem==8) words[7]^=1;
        if (problem==9) words[12]=0;
        if (problem==10) words[13]+=4096*128;
        if (problem==11) words[5*N-1]+=128;
        if (problem==12) --n;
        if (problem==13) {words[5*N]=words[0];++n;}
        if (problem==14) words[15]=words[0];
        if (problem==15) {
            const auto t=words[5*N-5]&((1ull<<61)-1);
            const auto reference=t+PXIeBurstMaxTicks+1;
            words[5*N-4]=(3ull<<61)|reference;
            words[5*N-3]=(7ull<<61)|reference;
            words[5*N-2]=(5ull<<61)|((reference+3)*4096+0xac);
            words[5*N-1]=(4ull<<61)|(PXIeBurstMaxTicks+1+170002);
        }
        for (unsigned j=0;j<n;++j) pxie::putLE64(data[0]+8*j,words[j]);
        reg(a)=v-n*8;
        reg(0x22a0)=n*8;
    }
};
using ComparatorBus=StepsBus<4>;
