#pragma once
#include <stdint.h>

// Only CPU-side memory, before PrepareForDMA or after CompleteDMA. The DMA
// address space, descriptors, transaction size and sample layout are unchanged.
namespace topaz::dma::payload {
constexpr uint8_t canary(unsigned j) { return uint8_t(0x79 ^ j ^ (j>>8)); }

// j is 8-byte aligned relative to the buffer, even if its address is not.
// The next seven offsets change only the low three bits of j. The XOR
// reproduces the byte-at-a-time pattern, including the 256-byte boundary.
constexpr uint64_t sentinel(unsigned j) {
    return (uint64_t(canary(j))*UINT64_C(0x0101010101010101))^UINT64_C(0x0706050403020100);
}
inline uint64_t little(uint64_t x) {
#if __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    return __builtin_bswap64(x);
#else
    return x;
#endif
}
inline uint64_t read(const uint8_t *p) {
    uint64_t value;
    __builtin_memcpy(&value,p,sizeof value);
    return little(value);
}
inline void fill(uint8_t *p,unsigned bytes) {
    // The pattern depends only on the low 16 offset bits. Generate one
    // full period and repeat it before any mapping is prepared.
    constexpr unsigned period=1u<<16;
    const unsigned seed=bytes<period ? bytes:period;
    unsigned j=0;
    for (;j<(seed&~7u);j+=8) {
        const uint64_t value=little(sentinel(j));
        __builtin_memcpy(p+j,&value,sizeof value);
    }
    for (;j<seed;++j) p[j]=canary(j);
    while (j<bytes) {
        const unsigned n=bytes-j<period ? bytes-j:period;
        __builtin_memcpy(p+j,p,n);
        j+=n;
    }
}

// Compare to a freshly calculated pattern even for buffers spanning many
// periods. Short or partial transfers can end at any byte in the mapping.
inline bool guardIntact(const uint8_t *data,unsigned begin,unsigned bytes) {
    if (begin>bytes) return false;
    unsigned j=begin;
    uint64_t diff=0;
    for (;j<bytes && (j&7u);++j) diff|=data[j]^canary(j);
    for (;j<(bytes&~7u);j+=8) diff|=read(data+j)^sentinel(j);
    for (;j<bytes;++j) diff|=data[j]^canary(j);
    return diff==0;
}

// Descriptor headers are followed by zero padding to the end of the page.
template<unsigned Page,unsigned H>
bool linkIntact(const uint8_t *data,const uint8_t (&header)[H]) {
    static_assert(H<=Page && H%8==0 && Page%8==0);
    uint64_t diff=0;
    for (unsigned j=0;j<H;j+=8) diff|=read(data+j)^read(header+j);
    for (unsigned j=H;j<Page;j+=8) diff|=read(data+j);
    return diff==0;
}

// A single unchanged word invalidates the entire frame. Check all words
// before copying any bytes. On a fault retain the original prefix count
// for the existing failure report. Neither path reads beyond the credit.
template<unsigned N>
unsigned checkedCopy(const uint8_t *data,uint64_t (&out)[N]) {
    // For each aligned sentinel, bytes 0 and 2 differ by XOR 2. Exactly
    // one of their bit 1s is set. Both bits are zero on every valid ADC
    // word. A zero reduction rules out all sentinels in a single scan.
    uint64_t bits=0;
    for (unsigned i=0;i<N;++i) bits|=read(data+8*i);
    if (bits&UINT64_C(0x00020002)) {
        // Non-ADC data still gets the exact original test. Alignment,
        // variation and test pattern checks remain separate.
        bool stale=false;
        for (unsigned i=0;i<N;++i) stale|=read(data+8*i)==sentinel(8*i);
        if (stale) {
            for (unsigned i=0;i<N;++i) if (read(data+8*i)==sentinel(8*i)) return i;
            return 0; // Even a changing source must not produce a published frame.
        }
    }
#if __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    for (unsigned i=0;i<N;++i) out[i]=read(data+8*i);
#else
    __builtin_memcpy(out,data,sizeof out);
#endif
    return N;
}

enum class Codes { misaligned,constant,varied };

// A group holds four left-aligned 10-bit samples. Compare all lanes with
// the first sample, not the first group (a repeated group can vary by lane).
template<unsigned N>
Codes classify(const uint64_t (&words)[N]) {
    static_assert(N>0);
    const uint64_t first=uint16_t(words[0])*UINT64_C(0x0001000100010001);
    uint64_t changed=0;
    for (auto word:words) changed|=word^first;
    if ((first|changed)&UINT64_C(0x003f003f003f003f)) return Codes::misaligned;
    return changed ? Codes::varied:Codes::constant;
}
} // namespace topaz::dma::payload
