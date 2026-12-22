#pragma once
#include "../../Shared/Headers/TopazAPI.h"
#include <stdint.h>

namespace topaz::cross {
// A routed reference has a coarse timestamp. The high bits are the
// event tag, not part of the hardware counter. A seek is relative to
// its own slot; the DMA engine will add the fixed base independently.
struct Window {
    uint64_t start=0,reference=0,stop=0;
    uint32_t first=0,seek=0;
    static constexpr unsigned points=PXIeRecordPoints;
    static constexpr unsigned bytes=8,alignment=128,mask=alignment-1;
    static_assert(points==2048 && PXIeWaveBytes==16640 &&
                  PXIeRecordTimeFactor==8 && PXIeRecordSegments==2);
    template<unsigned Divisor=PXIeCrossDivisor,unsigned Stride=PXIeCrossStride>
    bool parse(const uint64_t *words,uint64_t previous=0) {
        static_assert((Divisor==1 && Stride==268435456) ||
                      (Divisor==1250 && Stride==16777216) || (Divisor==125 && Stride==262144));
        if (!words) return false;
        constexpr uint32_t tags[]={2,3,7,4};
        constexpr uint64_t field=(uint64_t(1)<<61)-1;
        for (unsigned i=0;i<4;++i) {
            if ((words[i]>>61)!=tags[i] || !(words[i]&field)) return false;
        }
        const uint64_t a=words[0]&field,r=words[1]&field,end=words[3]&field;
        if (a<=previous || r<=a || (words[2]&field)!=r || end>Stride/64) return false;
        // Guard all products before multiplication, including corrupted
        // timestamps from a previous acquisition or a wrapped slot.
        const uint64_t d=r-a;
        if constexpr (Divisor==1) if (d<PXIeCrossPreTicks) return false;
        if (d<points/2*Divisor/8 || d>uint64_t(Stride/bytes)*Divisor/8) return false;
        const uint64_t group=d*8/Divisor-points/2;
        const uint64_t aligned=(group*bytes)&~uint64_t(mask);
        if ((Divisor!=1 && aligned/alignment>UINT16_MAX) || aligned+PXIeWaveBytes>end*64 ||
            group*bytes+points*bytes>aligned+PXIeWaveBytes) return false;
        *this={a,r,end,uint32_t(group),uint32_t(aligned)};
        return true;
    }
};

struct Index {
    Window slots[2];
    template<unsigned Divisor=PXIeCrossDivisor,unsigned Stride=PXIeCrossStride>
    bool parse(const uint64_t *words,unsigned length) {
        Index out{};
        if (!words || length!=8 || !out.slots[0].parse<Divisor,Stride>(words) ||
            !out.slots[1].parse<Divisor,Stride>(words+4,out.slots[0].reference)) return false;
        *this=out;
        return true;
    }
};
} // namespace topaz::cross

