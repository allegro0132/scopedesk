#pragma once
#include <stdint.h>
#include "TopazAPI.h"

// A multi-turn capture keeps the same slot, fixed grant and 4 CPU slots as
// a 1 s capture. All schedule positions are absolute byte counters. Only
// the final address passed to the read port is reduced modulo the slot.
enum {
    PXIeTurn80Count=655, PXIeTurn100Count=817,
    PXIeTurn125Count=1021, PXIeTurn200Count=1634,
    PXIeTurnMaxCount=PXIeTurn200Count,
    PXIeTurnDeadlineUS=4480000,
    PXIeLarge250Count=518, PXIeLarge333Count=691,
    PXIeLarge400Count=829, PXIeLarge500Count=1039,
    PXIeLargeMaxCount=PXIeLarge500Count,
    PXIeEight200Count=108, PXIeEight400Count=219, PXIeEight500Count=276,
    // 85 logical blocks plus two groups of three redundant reads.
    PXIeEight667Count=91, PXIeEightMaxCount=PXIeEight500Count,
    PXIeSweep512K=0, PXIeSweep2M=1, PXIeSweep8M=2,
    // Keep every admitted stop below INT32_MAX, even at 500 MB/s.
    PXIeLarge500DeadlineUS=4240000,
    // D15 stops below the first valid four-second 200 MB/s cursor.
    PXIeFastDeadlineUS=1200000, PXIeFastCursorLimit=800000000,
    PXIeTurnFirst=PXIeRingStride/PXIeBulkBlockBytes,
    PXIeTurnSecond=2*PXIeRingStride/PXIeBulkBlockBytes+3,
    PXIeTurnOrdinary=4
};

static inline int PXIeLargeMethod(uint32_t s) {
    if (s>=PXIeRingEight200 && s<=PXIeRingEight667) return PXIeSweep8M;
    return s>=PXIeRingLarge250 && s<=PXIeRingLarge500 ? PXIeSweep2M:PXIeSweep512K;
}
static inline uint32_t PXIeSweepBlock(int size) {
    switch (size) {
    case PXIeSweep512K: return PXIeBulkBlockBytes;
    case PXIeSweep2M: return PXIeLargeBlockBytes;
    case PXIeSweep8M: return PXIeEightBlockBytes;
    default: return 0;
    }
}
static inline uint32_t PXIeSweepCount(int size) {
    switch (size) {
    case PXIeSweep512K: return PXIeTurnMaxCount;
    case PXIeSweep2M: return PXIeLargeMaxCount;
    case PXIeSweep8M: return PXIeEightMaxCount;
    default: return 0;
    }
}
static inline uint32_t PXIeTurnDeadline(uint32_t limit) {
    if (limit==PXIeEight667Count) return PXIeFastDeadlineUS;
    return (limit==PXIeLarge500Count || limit==PXIeEight500Count) ? PXIeLarge500DeadlineUS:PXIeTurnDeadlineUS;
}
static inline int PXIeTurnMethod(uint32_t s) {
    return s>=PXIeRingTurn80 && s<=PXIeRingEight667;
}
static inline uint32_t PXIeTurnForLimit(uint32_t n) {
    switch(n) {
    case PXIeTurn80Count: return PXIeRingTurn80;
    case PXIeTurn100Count: return PXIeRingTurn100;
    case PXIeTurn125Count: return PXIeRingTurn125;
    case PXIeLarge250Count: return PXIeRingLarge250;
    case PXIeLarge333Count: return PXIeRingLarge333;
    case PXIeLarge400Count: return PXIeRingLarge400;
    case PXIeLarge500Count: return PXIeRingLarge500;
    case PXIeEight200Count: return PXIeRingEight200;
    case PXIeEight400Count: return PXIeRingEight400;
    case PXIeEight500Count: return PXIeRingEight500;
    case PXIeEight667Count: return PXIeRingEight667;
    case PXIeTurn200Count: return PXIeRingTurn200;
    default: return 0;
    }
}
static inline uint32_t PXIeTurnCursorLimit(uint32_t n) {
    switch(n) {
    case PXIeTurn80Count: return 80*PXIeTurnDeadlineUS;
    case PXIeTurn100Count: return 100*PXIeTurnDeadlineUS;
    case PXIeTurn125Count: return 125*PXIeTurnDeadlineUS;
    case PXIeLarge250Count: return 250*PXIeTurnDeadlineUS;
    case PXIeLarge333Count: return (uint32_t)((uint64_t)PXIeTurnDeadlineUS*1000/3);
    case PXIeLarge400Count: return 400*PXIeTurnDeadlineUS;
    case PXIeEight667Count: return PXIeFastCursorLimit;
    case PXIeEight500Count: case PXIeLarge500Count: return 500*PXIeLarge500DeadlineUS;
    case PXIeEight200Count: return 200*PXIeTurnDeadlineUS;
    case PXIeEight400Count: return 400*PXIeTurnDeadlineUS;
    case PXIeTurn200Count: return 200*PXIeTurnDeadlineUS;
    default: return 0;
    }
}

// Physical ordinals include three extra reads for each slot rollover.
// Keep a group indivisible for STOP, progress, replay and the next ARM.
// All arithmetic below is bounded by seven laps and a 2,005,401,600 B
// payload. A malformed count or index never becomes a valid seek.
static inline uint32_t PXIeSweepEdge(uint32_t lap,int large) {
    const uint32_t block=PXIeSweepBlock(large);
    if (!block || lap>=(large ? 7u:2u)) return UINT32_MAX;
    return ((lap+1)*PXIeRingStride)/block+lap*3;
}
static inline uint32_t PXIeSweepLaps(uint32_t count,int large) {
    if (count>PXIeSweepCount(large)) return 0;
    if (!large) return (count>=PXIeTurnFirst+4)+(count>=PXIeTurnSecond+4);
    uint32_t laps=0;
    while (laps<7 && count>=PXIeSweepEdge(laps,large)+4) ++laps;
    return laps;
}
static inline int PXIeSweepComplete(uint32_t count,int large) {
    if (!count || count>PXIeSweepCount(large)) return 0;
    const uint32_t laps=PXIeSweepLaps(count,large);
    return laps==(large ? 7u:2u) || count<=PXIeSweepEdge(laps,large);
}
static inline uint32_t PXIeSweepLogical(uint32_t count,int large) {
    return PXIeSweepComplete(count,large) ? count-3*PXIeSweepLaps(count,large):0;
}
static inline uint32_t PXIeSweepPrefix(uint32_t blocks,int large) {
    if (!PXIeSweepCount(large) || blocks>PXIeSweepCount(large)-(large ? 21:6)) return UINT32_MAX;
    return blocks+3*((blocks*PXIeSweepBlock(large))/PXIeRingStride);
}
static inline uint32_t PXIeSweepMatches(uint32_t count,int large) {
    return PXIeSweepComplete(count,large) ? count-1-PXIeSweepLaps(count,large):0;
}
typedef struct PXIeTurnWindow {
    uint32_t part,start,seek,pace,ready,overlap,skip,keep;
} PXIeTurnWindow;

static inline PXIeTurnWindow PXIeSweepAt(uint32_t index,int large) {
    PXIeTurnWindow w={UINT32_MAX,UINT32_MAX,UINT32_MAX,UINT32_MAX,UINT32_MAX,0,0,0};
    if (index>=PXIeSweepCount(large)) return w;
    const uint32_t laps=PXIeSweepLaps(index,large);
    const uint32_t maxLaps=large ? 7:2;
    const uint32_t edge=laps<maxLaps ? PXIeSweepEdge(laps,large):UINT32_MAX;
    const uint32_t block=PXIeSweepBlock(large), width=block+PXIeStreamOverlap;
    if (index>=edge) {
        // Read the last full window twice and the next full window twice.
        // Compare whole duplicates. Only the second copies contribute.
        const uint32_t boundary=(laps+1)*PXIeRingStride;
        const uint32_t tail=boundary%block;
        w.part=index-edge;
        w.start=boundary-(w.part<2 ? width:0);
        w.pace=boundary;
        w.overlap=w.part==0 ? width-tail+PXIeStreamOverlap :
                  w.part==2 ? 0:width;
        if (w.part==1) {w.skip=width-tail; w.keep=tail;}
        if (w.part==3) w.keep=block-tail;
    } else {
        w.part=PXIeTurnOrdinary;
        w.start=(index-3*laps)*block;
        w.pace=w.start;
        w.keep=block;
        w.overlap=index ? PXIeStreamOverlap:0;
        if (laps && index==PXIeSweepEdge(laps-1,large)+4)
            w.overlap+=laps*PXIeRingStride%block;
    }
    w.seek=w.start%PXIeRingStride;
    w.ready=w.pace+width+64+PXIeStreamGuard;
    return w;
}
static inline int PXIeTurnWithin(uint32_t index,uint32_t raw,uint32_t limit) {
    if (index>=limit || raw>=PXIeTurnCursorLimit(limit)) return 0;
    const PXIeTurnWindow w=PXIeSweepAt(index,PXIeLargeMethod(PXIeTurnForLimit(limit)));
    return raw>=w.ready && raw-w.start<PXIeRingStride-PXIeStreamGuard;
}
// The original 491,520-byte profile remains readable without a selector.
static inline uint32_t PXIeTurnLaps(uint32_t n) {return PXIeSweepLaps(n,0);}
static inline int PXIeTurnComplete(uint32_t n) {return PXIeSweepComplete(n,0);}
static inline uint32_t PXIeTurnLogical(uint32_t n) {return PXIeSweepLogical(n,0);}
static inline uint32_t PXIeTurnPrefix(uint32_t n) {return PXIeSweepPrefix(n,0);}
static inline uint32_t PXIeTurnMatches(uint32_t n) {return PXIeSweepMatches(n,0);}
static inline PXIeTurnWindow PXIeTurnAt(uint32_t n) {return PXIeSweepAt(n,0);}
// A previous multi-turn end is an absolute byte count. It authenticates a
// retained idle counter only. It is never a seek address or a new start.
// Rates occupy disjoint intervals above one slot. A retained method
// also distinguishes two window widths at the same nominal rate.
static inline int PXIeTurnTerminal(uint32_t method,uint32_t raw) {
    if (raw&63u) return 0;
    uint32_t count;
    switch(method) {
    case PXIeRingTurn80: count=PXIeTurn80Count; break;
    case PXIeRingTurn100: count=PXIeTurn100Count; break;
    case PXIeRingTurn125: count=PXIeTurn125Count; break;
    case PXIeRingLarge250: count=PXIeLarge250Count; break;
    case PXIeRingLarge333: count=PXIeLarge333Count; break;
    case PXIeRingLarge400: count=PXIeLarge400Count; break;
    case PXIeRingLarge500: count=PXIeLarge500Count; break;
    case PXIeRingEight200: count=PXIeEight200Count; break;
    case PXIeRingEight400: count=PXIeEight400Count; break;
    case PXIeRingEight500: count=PXIeEight500Count; break;
    case PXIeRingEight667: count=PXIeEight667Count; break;
    case PXIeRingTurn200: count=PXIeTurn200Count; break;
    default: return 0;
    }
    return PXIeTurnWithin(count-1,raw,count);
}
#ifdef __cplusplus
static_assert(PXIeRingStride<(PXIeTurn80Count-3)*PXIeBulkBlockBytes &&
              80*PXIeTurnDeadlineUS<(PXIeTurn100Count-3)*PXIeBulkBlockBytes &&
              100*PXIeTurnDeadlineUS<(PXIeTurn125Count-3)*PXIeBulkBlockBytes &&
              125*PXIeTurnDeadlineUS<(PXIeTurn200Count-6)*PXIeBulkBlockBytes);
static_assert(PXIeTurnFirst==546 && PXIeTurnSecond==1095);
static_assert(PXIeRingStride%PXIeBulkBlockBytes==65536 &&
              2*PXIeRingStride%PXIeBulkBlockBytes==131072);
static_assert((PXIeTurnMaxCount-6)*PXIeBulkBlockBytes<3*PXIeRingStride);
static_assert(200*PXIeTurnDeadlineUS<(PXIeLarge250Count-9)*PXIeLargeBlockBytes &&
              250*PXIeTurnDeadlineUS<(PXIeLarge333Count-12)*PXIeLargeBlockBytes &&
              uint64_t(PXIeTurnDeadlineUS)*1000/3<(PXIeLarge400Count-15)*PXIeLargeBlockBytes &&
              400*PXIeTurnDeadlineUS<(PXIeLarge500Count-21)*PXIeLargeBlockBytes &&
              500*PXIeLarge500DeadlineUS<INT32_MAX);
// The 2 MiB schedule crosses at most seven times. No boundary is
// aligned with a block, and all split lengths are whole preview units
// or integral groups of eight bytes, with room for a 256-byte seam.
static_assert(uint64_t(PXIeLargeMaxCount-21)*PXIeLargeBlockBytes<8ull*PXIeRingStride);
static_assert(PXIeLargeBlockBytes==1966080 && PXIeRingStride%PXIeLargeBlockBytes==1048576);
static_assert(PXIeEightBlockBytes==7864320 && PXIeRingStride%PXIeEightBlockBytes==1048576);
static_assert((PXIeEight667Count-6)*PXIeEightBlockBytes==668467200 &&
              uint64_t(PXIeFastDeadlineUS)*8000u/12==PXIeFastCursorLimit &&
              125*PXIeTurnDeadlineUS<(PXIeEight667Count-6)*PXIeEightBlockBytes &&
              PXIeFastCursorLimit<(PXIeTurn200Count-6)*PXIeBulkBlockBytes &&
              PXIeFastCursorLimit<(PXIeEight200Count-6)*PXIeEightBlockBytes);
static_assert((PXIeEight200Count-6)*PXIeEightBlockBytes==802160640 &&
              (PXIeEight400Count-15)*PXIeEightBlockBytes==1604321280 &&
              (PXIeEight500Count-21)*PXIeEightBlockBytes==2005401600 &&
              uint64_t(PXIeEightMaxCount-21)*PXIeEightBlockBytes<8ull*PXIeRingStride);
#endif
