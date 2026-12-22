#pragma once
#include "../../Shared/Headers/TopazAPI.h"
#include "../../Shared/Headers/TomicTables.h"
#include <stdint.h>

// Fixed two-input diagnostic. An observed reference, not a host offset,
// determines the only two windows eligible for analog readback.
namespace topaz::analog {
struct EdgeWindow {
    uint64_t start=0,reference=0,stop=0,tdc=0;
    uint32_t first=0,seek=0;
    static constexpr uint32_t width=8,alignment=128,pre=1024,div=PXIeStreamDivisor;
    static constexpr uint32_t span=PXIeRingStride;
    static_assert(PXIeRecordPoints==2048 && PXIeWaveBytes==16640 && PXIeRecordTimeFactor==8 &&
                  div==1250 && span==268435456 && PXIeRecordSegments==2);
    bool build(const uint64_t (&s)[8],uint64_t previous,PXIeTomicTDC bounds) {
        if (s[2]<=previous || s[2]>=s[3] || s[3]!=s[7] ||
            !s[4] || s[4]>span/64 || !s[5] ||
            !pxieTomicReferenceOK(s[5],s[3],div)) return false;
        const auto ticks=s[3]-s[2];
        if (ticks<128*div || ticks>uint64_t(span/width)*div/8) return false;
        // k1213 subtracts a fraction of one phase tick. Keep it rational
        // until the integer division, including a borrow across a burst.
        const auto lo=bounds.minCode, hi=bounds.maxCode;
        if (lo>=hi || hi>255) return false;
        const auto raw=uint32_t(s[5]&255);
        const auto clip=(raw<lo?lo:raw>hi?hi:raw)-lo;
        const auto scale=hi-lo;
        // ticks is already bounded by one slot. The numerator is < 2^45.
        const auto referenceGroup=((ticks*16+((s[5]>>8)&15))*scale-clip)/(2*div*scale);
        if (referenceGroup<pre) return false;
        const auto group=referenceGroup-pre;
        const auto offset=group*width/alignment*alignment;
        if (offset+PXIeWaveBytes>s[4]*64 ||
            (group+PXIeRecordPoints)*width>offset+PXIeWaveBytes) return false;
        *this={s[2],s[3],s[4],s[5],uint32_t(group),uint32_t(offset)};
        return true;
    }
    bool covers(uint64_t cursor) const {
        return cursor>=64 && cursor%64==0 && cursor<stop*64 &&
               cursor-64<=uint64_t(first+pre)*width;
    }
};
struct EdgeIndex {
    EdgeWindow slots[2]{};
    bool parse(const uint64_t *words,unsigned size,PXIeTomicTDC bounds) {
        static_assert(PXIeEventCapacity==11);
        if (!words || size!=10) return false;
        uint64_t s[2][8]{};
        unsigned seen[8]{};
        for (unsigned i=0;i<size;++i) {
            const auto tag=words[i]>>61;
            const auto value=words[i]&((uint64_t(1)<<61)-1);
            if (!(0xbc & (1u<<tag)) || !value || seen[tag]>=2) return false;
            s[seen[tag]++][tag]=value;
        }
        EdgeIndex result{};
        if (!result.slots[0].build(s[0],0,bounds) ||
            !result.slots[1].build(s[1],result.slots[0].reference,bounds)) return false;
        *this=result;
        return true;
    }
};
} // namespace topaz::analog
