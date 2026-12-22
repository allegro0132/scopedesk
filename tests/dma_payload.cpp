// Compare the DMA CPU path to scalar byte and sample oracles. Nothing here
// links DriverKit, opens a device or dereferences an IOVA.
#include <algorithm>
#include <cassert>
#include <cstdio>
#include <cstring>
#include <memory>
#include <vector>
#include "../Driver/DMA/DMAPayload.hpp"
#include "../Shared/Headers/TopazAPI.h"

namespace cpu=topaz::dma::payload;
using cpu::Codes;
constexpr uint8_t reference(unsigned j) {return uint8_t(0x79^j^(j>>8));}

static void guards() {
    for (unsigned lead=0;lead<8;++lead) {
        std::vector<uint8_t> buf(PXIeBulkBufferBytes+16);
        for (unsigned n=0;n<514;++n) {
            std::fill_n(buf.begin(),n+16,0x53);
            cpu::fill(buf.data()+lead,n);
            for (unsigned k=0;k<n+16;++k)
                assert(buf[k]==(k>=lead && k-lead<n ? reference(k-lead):0x53));
        }
        uint8_t *p=buf.data()+lead;
        cpu::fill(p,PXIeBulkBufferBytes);
        for (unsigned j=0;j<PXIeBulkBufferBytes;++j)
            assert(p[j]==reference(j) && cpu::canary(j)==reference(j));
    }
}

// Arbitrary short datagrams and the exact edges of the 64 KiB seed.
// Allocate the exact tail so the sanitizer catches even one extra byte.
static void partialGuards() {
    constexpr unsigned period=65536;
    for (unsigned offset=0;offset<period;offset+=8) {
        assert((reference(offset)^reference(offset+2))==2);
        const auto mask=cpu::sentinel(offset)&UINT64_C(0x20002);
        assert(mask==2 || mask==0x20000);
    }
    for (unsigned lead=0;lead<8;++lead) {
        for (unsigned n : {1u,2u,7u,8u,9u,15u,16u,17u,511u,512u,513u,16384u,
                           period-1,period,period+1,2*period-1,2*period,2*period+7,
                           unsigned(PXIeBulkBufferBytes),unsigned(PXIeLargeBufferBytes),unsigned(PXIeEightBufferBytes)}) {
            auto buffer=std::make_unique<uint8_t[]>(n+lead);
            uint8_t *p=buffer.get()+lead;
            cpu::fill(p,n);
            for (unsigned j=0;j<n;++j) assert(p[j]==reference(j));
            assert(!cpu::guardIntact(p,n+1,n));
            assert(cpu::guardIntact(p,n,n));
            for (unsigned first : {0u,1u,7u,8u,9u,n/2,n-1,period-1,period,period+1,
                                   unsigned(PXIeWaveBytes),unsigned(PXIeStreamWindowBytes),
                                   unsigned(PXIeDoubleWindowBytes),unsigned(PXIeBulkWindowBytes),
                                   unsigned(PXIeLargeWindowBytes),unsigned(PXIeEightWindowBytes)}) {
                if (first>=n) continue;
                if (first) p[first-1]^=0x80;
                assert(cpu::guardIntact(p,first,n));
                for (unsigned j : {first,first+(n-first)/2,n-1}) {
                    p[j]^=uint8_t(1u<<(lead%8));
                    assert(!cpu::guardIntact(p,first,n));
                    p[j]^=uint8_t(1u<<(lead%8));
                }
                if (first) p[first-1]^=0x80;
            }
        }
    }
    for (unsigned n=1;n<24;++n) {
        auto p=std::make_unique<uint8_t[]>(n);
        cpu::fill(p.get(),n);
        for (unsigned first=0;first<=n;++first)
            for (unsigned j=0;j<n;++j) {
                p[j]^=0x04;
                assert(cpu::guardIntact(p.get(),first,n)==(j<first));
                p[j]^=0x04;
            }
    }
}

static void descriptors() {
    constexpr unsigned page=16384;
    uint8_t header[512]{};
    for (unsigned j=0;j<sizeof header;++j) header[j]=uint8_t(73*j);
    for (unsigned lead=0;lead<8;++lead) {
        auto buffer=std::make_unique<uint8_t[]>(page+lead);
        auto *p=buffer.get()+lead;
        std::memcpy(p,header,sizeof header);
        assert(cpu::linkIntact<page>(p,header));
        for (unsigned j=0;j<page;++j) {
            p[j]^=uint8_t(1u<<lead);
            assert(!cpu::linkIntact<page>(p,header));
            p[j]^=uint8_t(1u<<lead);
        }
        assert(cpu::linkIntact<page>(p,header));
    }
}

template<unsigned N>
struct Frame {
    uint64_t words[N];
    bool unchanged() const {
        for (auto w:words) if (w!=UINT64_MAX) return false;
        return true;
    }
    void compare() const {
        bool varied=false,misaligned=false;
        for (unsigned i=0;i<4*N;++i) {
            const auto v=uint16_t(words[i/4]>>(16*(i%4)));
            misaligned|=(v&63)!=0;
            varied|=v!=uint16_t(words[0]);
        }
        const auto expected=misaligned ? Codes::misaligned:varied ? Codes::varied:Codes::constant;
        assert(cpu::classify(words)==expected);
    }
};

template<unsigned bytes>
static void windows() {
    static_assert(bytes%8==0);
    constexpr unsigned n=bytes/8;
    auto frame=std::make_unique<Frame<n>>();
    for (unsigned lead=0;lead<8;++lead) {
        auto input=std::make_unique<uint8_t[]>(bytes+lead);
        auto *data=input.get()+lead;
        // Change only one byte per word, cycling through all byte positions.
        for (unsigned j=0;j<bytes;++j) data[j]=reference(j)^uint8_t(j%8==(j/8+lead)%8);
        auto &dest=frame->words;
        assert(cpu::checkedCopy(data,dest)==n);
        for (unsigned j=0;j<bytes;++j) assert(uint8_t(dest[j/8]>>(8*(j%8)))==data[j]);
        std::fill_n(dest,n,UINT64_MAX);
        for (unsigned i : {0u,1u,31u,32u,n/2,n-2,n-1}) {
            const unsigned offset=8*i+(i+lead)%8;
            data[offset]^=1;
            assert(cpu::checkedCopy(data,dest)==i && frame->unchanged());
            data[offset]^=1;
        }
        cpu::fill(data,bytes);
        assert(cpu::checkedCopy(data,dest)==0 && frame->unchanged());
    }
    auto &w=frame->words;
    for (unsigned i=0;i<n;++i) w[i]=UINT64_C(0xffc000007fc08000);
    frame->compare();
    assert(cpu::classify(w)==Codes::varied);
    for (unsigned bit=0;bit<64;++bit) {
        w[n-1]^=UINT64_C(1)<<bit;
        frame->compare();
        w[n-1]^=UINT64_C(1)<<bit;
    }
    std::fill_n(w,n,UINT64_MAX);
    assert(cpu::classify(w)==Codes::misaligned);
    frame->compare();
}

// Exercise the ADC fast path with injected single and multiple unchanged
// words. Input and output are deliberately not aliased.
template<unsigned n> static void cleanAndStale() {
    auto dest=std::make_unique<Frame<n>>();
    auto &out=dest->words;
    auto input=std::make_unique<uint8_t[]>(8*n+3);
    uint8_t *p=input.get()+3;
    for (unsigned j=0;j<8*n;j+=2) {
        const auto v=uint16_t((j*37+11)<<6);
        p[j]=uint8_t(v);
        p[j+1]=uint8_t(v>>8);
    }
    assert(cpu::checkedCopy(p,out)==n);
    for (unsigned j=0;j<n;++j) assert(out[j]==cpu::read(p+8*j));
    assert(cpu::classify(out)==Codes::varied);
    // Each possible bit error must still copy when there is no complete
    // sentinel. The separate sample validator owns non-ADC faults.
    for (unsigned bit=0;bit<64;++bit) {
        unsigned k=(bit*113)%n;
        p[8*k+bit/8]^=uint8_t(1u<<(bit%8));
        assert(cpu::checkedCopy(p,out)==n && out[k]==cpu::read(p+8*k));
        assert(cpu::classify(out)==(bit%16<6 ? Codes::misaligned:Codes::varied));
        p[8*k+bit/8]^=uint8_t(1u<<(bit%8));
    }
    std::fill_n(out,n,UINT64_MAX);
    for (unsigned i=n;i>0;--i) {
        const unsigned k=i-1;
        if (n>1024 && k!=0 && k!=n/2 && k!=n-1 && k%8192>1 && k%8192!=8191) continue;
        for (unsigned byte=0;byte<8;++byte) p[k*8+byte]=reference(k*8+byte);
        assert(cpu::checkedCopy(p,out)==k && dest->unchanged());
    }
}

int main() {
    guards();
    partialGuards();
    descriptors();
    cleanAndStale<257>();
    cleanAndStale<PXIeWaveBytes/8>();
    cleanAndStale<PXIeStreamWindowBytes/8>();
    cleanAndStale<PXIeDoubleWindowBytes/8>();
    cleanAndStale<PXIeBulkWindowBytes/8>();
    cleanAndStale<PXIeLargeWindowBytes/8>();
    cleanAndStale<PXIeEightWindowBytes/8>();
    Frame<2> small{};
    for (unsigned i=0;i<=UINT16_MAX;++i) {
        const uint64_t equal=i*UINT64_C(0x0001000100010001);
        small.words[0]=equal;
        small.words[1]=equal;
        small.compare();
        for (unsigned lane=0;lane<4;++lane) {
            small.words[1]=equal^(UINT64_C(0xffc0)<<(lane*16));
            small.compare();
            small.words[1]=uint64_t(i)<<(lane*16);
            small.compare();
        }
    }
    windows<PXIeWaveBytes>();
    windows<PXIeStreamWindowBytes>();
    windows<PXIeDoubleWindowBytes>();
    windows<PXIeBulkWindowBytes>();
    windows<PXIeLargeWindowBytes>();
    windows<PXIeEightWindowBytes>();
    std::puts("DMA guards and samples: 6 extents, 8 alignments, 65536 lane values and unchanged-word rejection passed");
}
