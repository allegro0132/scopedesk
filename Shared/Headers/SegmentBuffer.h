#pragma once
#include <stdint.h>
#include "TopazAPI.h"

// Geometry only. A local timing receipt determines base and span. The
// caller separately checks the retained interval of every physical read.
// A slot has space for at most one wrap within a completed record.
enum {
    PXIeSegmentBytes = 8*(PXIeDepthPre+PXIeDepthPost),
    PXIeSegmentExtent = PXIeSegmentBytes+128,
    PXIeSegmentLast = PXIeSegmentExtent-PXIeBulkWindowBytes,
    PXIeSegmentTail = PXIeSegmentExtent-PXIeStreamWindowBytes
};

// Select one group to expand into 17 of the original short windows.
// Near an overlap, both neighboring large reads could straddle the end.
// Move one neighbor away by 30 KiB, spending one extra short window.
// This keeps all large transactions physically contiguous and every
// adjacent overlap at least 256 bytes, including the shifted final read.
static inline uint32_t PXIeSegmentGroup(uint64_t base,uint32_t span) {
    if ((span!=(1u<<28) && span!=(1u<<27) && span!=(1u<<26) && span!=(1u<<25)) || base%128u)
        return PXIeBufferWindows;
    const uint32_t edge=span-(uint32_t)(base%span);
    if (edge<PXIeBulkWindowBytes) return 0;
    if (edge>PXIeSegmentLast) return PXIeBufferWindows-1;
    return (edge-1)/PXIeBulkBlockBytes;
}

typedef struct {
    uint32_t first;
    uint32_t count;
} PXIeSegmentPage;

// A group journal always commits 53 pages per segment. Preserve these
// sequence numbers and the exact mapping size. One page is the witness,
// 42 are contiguous 480 KiB reads. Spread the 17 short wrap candidates
// over the remaining ten pages. No large transfer may straddle the ring.
enum { PXIeJointBlocksTag=0x4a423031, PXIeJointBlockPages=53 };
static inline PXIeSegmentPage PXIeJointBlockPageAt(uint32_t group,uint32_t page) {
    PXIeSegmentPage p={0,0};
    if (group>=PXIeBufferWindows || page>=PXIeJointBlockPages) return p;
    if (page<=group || page>group+10) {
        p.first=page+(page>group ? 7u:0u);
        p.count=1;
    } else {
        const uint32_t k=page-group-1;
        p.first=group+1+(17*k)/10;
        p.count=(17*(k+1))/10-(17*k)/10;
    }
    return p;
}
static inline PXIeSegmentPage PXIeSegmentPageAt(uint32_t group,uint32_t page) {
    PXIeSegmentPage p={0,0};
    if (group>=PXIeBufferWindows || page>=PXIeSegmentBufferPerSlot) return p;
    p.first=page+(page>group+2 ? 15u:page==group+2 ? 7u:0u);
    p.count=page==group+1 ? 8u:page==group+2 ? 9u:1u;
    return p;
}

typedef struct {
    uint32_t offset;
    uint32_t length;
} PXIeSegmentWindow;
// Local frame 0 is the independent witness around the reference tick.
// Each large window covers all the bytes of sixteen original windows.
// Keep the final aligned transaction wholly inside the measured extent.
static inline PXIeSegmentWindow PXIeSegmentAt(uint32_t group,uint32_t frame) {
    PXIeSegmentWindow w={0,0};
    if (group>=PXIeBufferWindows || frame>=PXIeSegmentBufferFrames) return w;
    if (!frame) {
        w.offset=8*(PXIeDepthPre-PXIeRecordPoints/2);
        w.length=PXIeWaveBytes;
    } else if (frame>group && frame<=group+17) {
        const uint32_t first=group*PXIeBulkUnits-(group>=2);
        const uint32_t at=(first+frame-group-1)*PXIeStreamBlockBytes;
        w.offset=at>PXIeSegmentTail ? (uint32_t)PXIeSegmentTail:at;
        w.length=PXIeStreamWindowBytes;
    } else {
        const uint32_t index=frame-1-(frame>group ? 16u:0u);
        uint32_t at=index*PXIeBulkBlockBytes;
        if (group>=2 && index+1==group) at-=PXIeStreamBlockBytes;
        if (group<=1 && index==group+1) at+=PXIeStreamBlockBytes;
        w.offset=at>PXIeSegmentLast ? (uint32_t)PXIeSegmentLast:at;
        w.length=PXIeBulkWindowBytes;
    }
    return w;
}
