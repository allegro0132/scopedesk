#pragma once
#include <stdint.h>
#include "TopazAPI.h"

// The address of every physical read stays in slot zero. At each turn
// collect two identical tails and two identical heads. Keep one copy of
// the logical window, with its two parts summing to exactly one block.
enum {
    PXIeFlowBlocks = 11719,
    PXIeFlowLimit = PXIeFlowBlocks+3,
    PXIeFlowTail = PXIeRingStride/PXIeStreamBlockBytes,
    PXIeFlowHead = PXIeFlowTail+2,
    PXIeFlowResume = PXIeFlowHead+2,
    PXIeFlowTailBytes = PXIeRingStride%PXIeStreamBlockBytes,
    PXIeFlowHeadBytes = PXIeStreamBlockBytes-PXIeFlowTailBytes,
    PXIeFlowDeadlineUS = 48000000,
    PXIeFlowCursorLimit = 384000000,
    PXIeFlowMaxReads = 75000,
    PXIeFlowMaxWrites = 37500,
    PXIeLongFlowBlocks = 46875,
    PXIeLongFlowTurns = 5,
    PXIeLongFlowLimit = PXIeLongFlowBlocks+3*PXIeLongFlowTurns,
    PXIeLongFlowDeadlineUS = 192000000,
    PXIeSlowFlowDeadlineUS = 960000000,
    PXIeLongFlowCursorLimit = 1536000000,
    PXIeLongFlowMaxReads = 300000,
    PXIeLongFlowMaxWrites = 150000
};

static inline int PXIeFlowSelector(unsigned s) {
    return s==PXIeRingFortyFive || s==PXIeRing180 || s==PXIeRing900 ||
           s==PXIeRingDuoFortyFive || s==PXIeRingDuo180 || s==PXIeRingDuo900 ||
           s==PXIeRingDuoStart900 || s==PXIeRingDuoGate900;
}
static inline int PXIeFlowCount(unsigned limit) {
    return limit==PXIeFlowLimit || limit==PXIeLongFlowLimit;
}
static inline uint32_t PXIeFlowDeadline(unsigned limit,unsigned divisor) {
    if (limit==PXIeFlowLimit && divisor==1250) return PXIeFlowDeadlineUS;
    if (limit==PXIeLongFlowLimit && divisor==1250) return PXIeLongFlowDeadlineUS;
    if (limit==PXIeLongFlowLimit && divisor==6250) return PXIeSlowFlowDeadlineUS;
    return 0;
}
// Turns are numbered 1...5. The residue changes on every turn.
static inline uint32_t PXIeFlowBoundary(uint32_t turn) {
    return turn && turn<=PXIeLongFlowTurns ?
        turn*PXIeRingStride/PXIeStreamBlockBytes+3*(turn-1):UINT32_MAX;
}
// Count complete four-read groups in a prefix of physical frames.
static inline uint32_t PXIeFlowLaps(uint32_t physical) {
    uint32_t turns=0;
    while (turns<PXIeLongFlowTurns && physical>=PXIeFlowBoundary(turns+1)+4) ++turns;
    return turns;
}
// 0,1 are the two tail reads. 2,3 are the two head reads. 4 is ordinary.
static inline uint32_t PXIeFlowPart(uint32_t index) {
    if (index>=PXIeLongFlowLimit) return UINT32_MAX;
    const uint32_t edge=PXIeFlowBoundary(PXIeFlowLaps(index)+1);
    return index<edge ? 4u:index-edge;
}
static inline int PXIeFlowComplete(uint32_t physical) {
    if (!physical || physical>PXIeLongFlowLimit) return 0;
    return physical<=PXIeFlowBoundary(PXIeFlowLaps(physical)+1);
}
static inline uint32_t PXIeFlowLogical(uint32_t physical) {
    return PXIeFlowComplete(physical) ? physical-3*PXIeFlowLaps(physical):0;
}
// Number of physical reads needed to publish the given logical prefix.
static inline uint32_t PXIeFlowPrefix(uint32_t blocks) {
    if (blocks>PXIeLongFlowBlocks) return UINT32_MAX;
    uint32_t physical=blocks;
    for (uint32_t k=1;k<=PXIeLongFlowTurns;++k)
        if (blocks>k*PXIeRingStride/PXIeStreamBlockBytes) physical+=3;
    return physical;
}
static inline uint32_t PXIeFlowPhysical(uint32_t logical) {
    return logical<PXIeLongFlowBlocks ? PXIeFlowPrefix(logical):UINT32_MAX;
}
static inline uint32_t PXIeFlowStart(uint32_t index) {
    if (index>=PXIeLongFlowLimit) return UINT32_MAX;
    const uint32_t laps=PXIeFlowLaps(index),part=PXIeFlowPart(index);
    if (part<4) return (laps+1)*PXIeRingStride-(part<2 ? PXIeStreamWindowBytes:0);
    return (index-3*laps)*PXIeStreamBlockBytes;
}
static inline uint32_t PXIeFlowSeek(uint32_t index) {
    return index<PXIeLongFlowLimit ? PXIeFlowStart(index)%PXIeRingStride:UINT32_MAX;
}
static inline uint32_t PXIeFlowKeep(uint32_t index) {
    const uint32_t part=PXIeFlowPart(index);
    if (part==4) return PXIeStreamBlockBytes;
    if (part!=1 && part!=3) return 0;
    const uint32_t tail=((PXIeFlowLaps(index)+1)*PXIeRingStride)%PXIeStreamBlockBytes;
    return part==1 ? tail:PXIeStreamBlockBytes-tail;
}
static inline uint32_t PXIeFlowSkip(uint32_t index) {
    return PXIeFlowPart(index)==1 ? PXIeStreamWindowBytes-PXIeFlowKeep(index):0;
}
static inline uint32_t PXIeFlowMatches(uint32_t physical) {
    // There is no common address between each second tail and first head.
    return PXIeFlowComplete(physical) ? physical-1-PXIeFlowLaps(physical):0;
}
static inline uint32_t PXIeFlowOverlap(uint32_t index) {
    if (!index || index>=PXIeLongFlowLimit || PXIeFlowPart(index)==2) return 0;
    return PXIeStreamWindowBytes-(PXIeFlowStart(index)-PXIeFlowStart(index-1));
}
static inline uint32_t PXIeFlowPace(uint32_t index) {
    // Collect all four reads only once the first full head is available.
    if (PXIeFlowPart(index)<4) return (PXIeFlowLaps(index)+1)*PXIeRingStride;
    return PXIeFlowStart(index);
}
static inline uint32_t PXIeFlowReady(uint32_t index) {
    return index<PXIeLongFlowLimit ? PXIeFlowPace(index)+PXIeStreamWindowBytes+64+PXIeStreamGuard:UINT32_MAX;
}
static inline int PXIeFlowWithin(uint32_t index,uint32_t after,uint32_t limit) {
    return PXIeFlowCount(limit) && index<limit && after>=PXIeFlowReady(index) &&
           after<(limit==PXIeFlowLimit ? PXIeFlowCursorLimit:PXIeLongFlowCursorLimit) &&
           after-PXIeFlowStart(index)<PXIeRingStride-PXIeStreamGuard;
}

#ifdef __cplusplus
static_assert(PXIeFlowTail==8738 && PXIeFlowTailBytes==4096 && PXIeFlowHeadBytes==26624);
static_assert(PXIeFlowBlocks*PXIeStreamBlockBytes+PXIeStreamWindowBytes<PXIeFlowCursorLimit);
static_assert(PXIeRingStride<PXIeFlowCursorLimit && PXIeFlowCursorLimit<2*PXIeRingStride);
static_assert(PXIeFlowDeadlineUS*8==PXIeFlowCursorLimit);
static_assert(PXIeLongFlowBlocks*PXIeStreamBlockBytes==1440000000);
static_assert(PXIeLongFlowBlocks*PXIeStreamBlockBytes/PXIeRingStride==PXIeLongFlowTurns);
static_assert(PXIeLongFlowDeadlineUS*8==PXIeLongFlowCursorLimit);
static_assert(PXIeSlowFlowDeadlineUS==5*PXIeLongFlowDeadlineUS);
static_assert(PXIeLongFlowCursorLimit<6u*PXIeRingStride && PXIeLongFlowCursorLimit<INT32_MAX);
#endif
