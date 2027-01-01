#pragma once
#include "TopazAPI.h"
#include "RollingRing.h"

// Hardware multi-record Live. One software ARM requests many triggered
// records. The FPGA moves to the next onboard slot by itself, while closed
// slots and their timestamps leave by DMA. Two rings are involved:
//   onboard: slot = record % boardSlots, written by the acquisition engine
//   CPU:     slot = packet % capacity, written by the driver, read only
//            for the host, and released by the host's consumed count.
// Nothing here is a device address, a register value or a DMA descriptor.
enum {
    PXIeRecordRingProtocol = 1,
    PXIeRecordRingSignature = 0x4d524543u,
    // One header page, 256 receipts, and 4 MiB of sample data.
    PXIeRecordRingReceiptOffset = 16384,
    PXIeRecordRingReceipts = 256,
    PXIeRecordRingDataOffset = PXIeRecordRingReceiptOffset+PXIeRecordRingReceipts*256,
    PXIeRecordRingDataBytes = 4*1024*1024,
    PXIeRecordRingBytes = PXIeRecordRingDataOffset+PXIeRecordRingDataBytes,
    // Both banks of the card, 2 GiB, divided into equal slots. Each slot
    // holds one compact record with a whole transfer on both sides.
    PXIeRecordRingMiB = 2048,
    PXIeRecordRingShortSpan = 1<<18, PXIeRecordRingLongSpan = 1<<20,
    // Records of one circular ARM. All of their timestamps fit a single
    // credit grant that is no larger than one long waveform read.
    PXIeRecordRingRun = 12288,
    // Driver build 407 used a quarter of the memory. It does not publish a
    // size, a policy or a total.
    PXIeRecordRingEarlyMiB = 512, PXIeRecordRingEarlyRun = 3968,
    PXIeRecordRingWitness = 64,
    PXIeRecordRingHeartbeatUS = 5000000,
    // What happens when every onboard slot holds a record. Both policies
    // use the same engine, slots, receipts and reader.
    //   Circular: keep acquiring and reuse the oldest slot.
    //   Fill: the FPGA is asked for no more records than there are slots,
    //   so it stops by itself and no record is ever overwritten.
    PXIeRecordRingCircular = 0, PXIeRecordRingFill = 1,
    // Published by drivers that accept a policy. Others only circulate.
    PXIeRecordRingPolicyProtocol = 1,
    // An optional fifth scalar (samples per input). With this capability
    // the same ARM may use a full slot. Each CPU packet then carries one
    // bounded DMA window, never the whole slot. One slot can be 2 GiB.
    PXIeRecordRingDepthProtocol = 2,
    // One finite hardware ARM per group member. With only one DRAM
    // slot the host requests a second arm after both readers return.
    PXIeRecordGroupProtocol = 2,
    PXIeRecordGroupProbe = 0x50464931,
    PXIeRecordGroupProbeUS = 900000,
    PXIeRecordGroupGraceUS = 750000,
    PXIeRecordRingPacketBytes = 512*1024,
    // In the otherwise unused part of the Live control page.
    PXIeRecordRingControlOffset = 256,
    // Summary words returned when the request ends.
    // A clean pre-ARM cancellation must prove all resources are idle.
    PXIeRecordRingIdleProof = 0x7ff,
    PXIeRecordRingWords = 16
};
typedef enum {
    PXIeRecordRingIdle = 0, PXIeRecordRingArming = 1, PXIeRecordRingRunning = 2,
    PXIeRecordRingClosed = 3, PXIeRecordRingFailed = 4
} PXIeRecordRingState;

// Read-only. An ordinal publishes the associated fields, once, with
// release ordering. A peer grant identifies the actual receiver ARM.
// All times except hardware REF counters are monotonic host microseconds.
typedef struct {
    uint32_t version, role, ordinal, io, holdoffTicks, peerOrdinal;
    uint64_t readyUS, readyBytes, enabledUS, peerReadyUS, armedUS, stoppedUS, releasedUS;
    uint64_t testOnUS, testOffUS;
    uint32_t idleChecks, enableRead, count, testChecks;
    uint32_t ready, armed, stopped, peerClosed;
} PXIeRecordGroupStamp;

static inline void PXIeRecordGroupPublish(uint32_t *word,uint32_t ordinal) {
    __atomic_store_n(word,ordinal,__ATOMIC_RELEASE);
}
static inline uint32_t PXIeRecordGroupLoad(const uint32_t *word) {
    return __atomic_load_n(word,__ATOMIC_ACQUIRE);
}

// Counters of the whole request, including all of its software ARMs.
typedef struct {
    // Records completed by the FPGA, copied to the CPU ring, and lost.
    uint64_t triggers, published, overwritten;
    // Records completed before STOP that the host no longer asked for.
    uint64_t discarded;
    // Accumulated time with the trigger engine armed, and between two ARMs.
    uint64_t armedUS, gapUS;
    uint64_t polledUS;
    uint32_t runs, backlog;
    uint32_t state, seen;
} PXIeRecordRingStatus;

typedef struct {
    uint32_t signature, version;
    uint64_t registry, ticket;
    uint32_t points, capacity, boardSlots, boardSpan;
    uint32_t divider, leadTicks, trailTicks, eventWords;
    uint32_t lowDAC, highDAC, offsetDAC[2];
    uint32_t minCode, maxCode;
    uint64_t beganUS, priorReference;
    uint32_t phase, produced;
    // Odd while the driver updates status. Never a lock on the producer.
    uint32_t revision, fault;
    uint32_t faultAt, faultValue;
    PXIeRecordRingStatus status;
    // The accepted policy and the records requested per ARM. Driver build
    // 407 leaves both at zero.
    uint32_t policy, total;
    // Append only. The original layout, including status and the two
    // 32-bit low words, is unchanged for compact records.
    uint32_t depthProtocol, leadHigh, trailHigh;
    // Former zero padding. Nonzero only after all four lanes have aligned
    // and the requested single-input factory trims have been read back.
    uint32_t converterKey;
    uint64_t progress;
    // Valid only with priorReference. Earlier drivers zero this padding.
    uint64_t priorTrailTicks;
    PXIeRecordGroupStamp group;
    // Nonzero only for the host's explicit, disconnected reference test.
    uint32_t referenceTag;
} PXIeRecordRingHeader;

// This tag cannot be a legal point count. No mutable field in the
// consumer page can change an ordinary acquisition into a reference.
// v1 waited for an analog edge. v2 has a separate, internal REF pulse
// and no TDC word. A calibration must never impersonate an input event.
enum { PXIeQuadReferenceProtocol=2, PXIeQuadLegacyTag=0x35524731, PXIeQuadReferenceTag=0x35524732,
       PXIeQuadReferenceRecords=2, PXIeQuadReferenceUS=250000 };

enum { PXIeRecordRingFirst = 1, PXIeRecordRingWitnessed = 2, PXIeRecordRingWrapped = 4 };
typedef struct {
    // Monotonic across the request. A step above one is a lost record.
    uint64_t trigger, overwritten;
    // Unmodified timestamp words: START, REF, SYNC, TDC and STOP. A digital
    // trigger has no TDC word.
    uint64_t event[5];
    uint64_t armedUS, observedUS, readUS, publishedUS;
    uint32_t sequence, run, record, slot;
    uint32_t skipGroups, transfers, dmaUS, flags;
    uint32_t backlog, bytes;
    PXIeRollingDMA dma[2];
    // Zero on compact records. For full slots page 0 is an independent
    // reference read, pages 1...pages cover the slot in physical order.
    // sequence counts complete records, commit counts CPU packets.
    uint32_t page, pages, seek, overlap;
    uint64_t written;
    // The CPU packet number plus one, written last.
    uint32_t commit, reserved2;
} PXIeRecordRingReceipt;

// Policy and limit are written once before the request. The limit applies to
// Fill only: a record count up to the number of slots, or zero for all.
// Appended to the original four words. A reader that will keep consuming
// after STOP asks for every surviving closed record. A rejected receipt
// revokes this opt-in even while draining. Neither value is a DMA credit.
enum { PXIeRecordRingKeepClosed = 1, PXIeRecordRingAbort = 2 };
typedef struct {
    uint32_t consumed, heartbeat, policy, limit, onStop;
    // Both fixed test words are zero in ScopeDesk. The loopback CLI can
    // request one bounded pulse train on a listening card, after TX ARM.
    uint32_t group, fixture, testReady;
} PXIeRecordRingControl;

static inline int PXIeRecordRingPaged(uint32_t points) {
    return pxieRecordLength(points);
}
static inline uint32_t PXIeRecordRingCapacity(uint32_t points) {
    return points==4096 ? 256:points==16384 ? 64:points==65536 ? 16:
        PXIeRecordRingPaged(points) ? PXIeRecordRingDataBytes/PXIeRecordRingPacketBytes:0;
}
static inline uint32_t PXIeRecordRingSpan(uint32_t points) {
    return points==4096 || points==16384 ? PXIeRecordRingShortSpan:points==65536 ? PXIeRecordRingLongSpan:
        PXIeRecordRingPaged(points) ? (points+PXIeRecordGuard)*4:0;
}
// Records of one circular ARM with this much memory. Zero for any other size.
static inline uint32_t PXIeRecordRingRunOf(uint32_t mib) {
    return mib==PXIeRecordRingMiB ? PXIeRecordRingRun:mib==PXIeRecordRingEarlyMiB ? PXIeRecordRingEarlyRun:0;
}
static inline uint32_t PXIeRecordRingSlotsOf(uint32_t points,uint32_t mib) {
    const uint32_t span=PXIeRecordRingSpan(points);
    if (PXIeRecordRingPaged(points) && mib!=PXIeRecordRingMiB) return 0;
    return span && PXIeRecordRingRunOf(mib) ? (mib<<20)/span:0;
}
// Records requested per ARM. Zero rejects the combination.
static inline uint32_t PXIeRecordRingTotalOf(uint32_t points,uint32_t mib,uint32_t policy,uint32_t limit) {
    const uint32_t slots=PXIeRecordRingSlotsOf(points,mib);
    if (policy==PXIeRecordRingCircular) {
        if (!slots || limit) return 0;
        // One slot has no safe read interval until the writer stops.
        // For larger records bound a run to two board turns: even if
        // every in-flight read is lapped, the final turn is recoverable.
        return !PXIeRecordRingPaged(points) ? PXIeRecordRingRunOf(mib):slots==1 ? 1:slots*2;
    }
    return policy==PXIeRecordRingFill && limit<=slots ? (limit ? limit:slots):0;
}
// The driver itself only knows the whole memory.
static inline uint32_t PXIeRecordRingSlots(uint32_t points) {
    return PXIeRecordRingSlotsOf(points,PXIeRecordRingMiB);
}
static inline uint32_t PXIeRecordRingTotal(uint32_t points,uint32_t policy,uint32_t limit) {
    return PXIeRecordRingTotalOf(points,PXIeRecordRingMiB,policy,limit);
}
// A group has exactly one or two closed, non-overlapping slots. The
// maximum pair mode and the two existing single-slot lengths are distinct.
static inline uint32_t PXIeRecordGroupCount(uint32_t points,int dual) {
    const uint32_t slots=PXIeRecordRingSlots(points);
    return slots ? (dual && slots>=2 ? 2u:1u):0u;
}
static inline uint32_t PXIeRecordGroupArmed(const PXIeRecordRingHeader *h) {return PXIeRecordGroupLoad(&h->group.armed);}
static inline uint32_t PXIeRecordGroupReady(const PXIeRecordRingHeader *h) {return PXIeRecordGroupLoad(&h->group.ready);}
static inline uint32_t PXIeRecordGroupStopped(const PXIeRecordRingHeader *h) {return PXIeRecordGroupLoad(&h->group.stopped);}
static inline void PXIeRecordGroupChoose(PXIeRecordRingControl *c,int fixture) {
    c->fixture=fixture ? (uint32_t)PXIeRecordGroupProbe:0;
    PXIeRecordGroupPublish(&c->group,PXIeRecordGroupProtocol);
}
static inline void PXIeRecordGroupTestReady(PXIeRecordRingControl *c,uint32_t ordinal) {
    PXIeRecordGroupPublish(&c->testReady,ordinal);
}
static inline PXIeRecordRingControl *PXIeRecordRingControlAt(void *controlPage) {
    return (PXIeRecordRingControl*)((uint8_t*)controlPage+PXIeRecordRingControlOffset);
}
static inline const PXIeRecordRingReceipt *PXIeRecordRingReceiptAt(const void *ring,uint32_t slot) {
    return (const PXIeRecordRingReceipt*)((const uint8_t*)ring+PXIeRecordRingReceiptOffset)+slot;
}
static inline const uint8_t *PXIeRecordRingDataAt(const void *ring,uint32_t points,uint32_t slot) {
    const uint32_t stride=PXIeRecordRingPaged(points) ? PXIeRecordRingPacketBytes:points*4;
    return (const uint8_t*)ring+PXIeRecordRingDataOffset+(uint64_t)slot*stride;
}
// State and elapsed microseconds within that state, for long fills/tails.
static inline uint64_t PXIeRecordRingProgress(const PXIeRecordRingHeader *h) {
    return __atomic_load_n(&h->progress,__ATOMIC_ACQUIRE);
}
static inline int PXIeRecordRingCodes(const uint8_t *data,uint32_t bytes) {
    if (!bytes || bytes>PXIeRecordRingPacketBytes || bytes%8) return 0;
    uint64_t bits=0;
    for (uint32_t i=0;i<bytes;i+=8) {
        uint64_t word;
        __builtin_memcpy(&word,data+i,8);
        bits|=word;
    }
    return !(bits&UINT64_C(0x003f003f003f003f));
}
static inline uint32_t PXIeRecordRingProduced(const PXIeRecordRingHeader *h) {
    return __atomic_load_n(&h->produced,__ATOMIC_ACQUIRE);
}
static inline void PXIeRecordRingPublish(PXIeRecordRingHeader *h,uint32_t count) {
    __atomic_store_n(&h->produced,count,__ATOMIC_RELEASE);
}
static inline uint32_t PXIeRecordRingPhase(const PXIeRecordRingHeader *h) {
    return __atomic_load_n(&h->phase,__ATOMIC_ACQUIRE);
}
static inline void PXIeRecordRingSetPhase(PXIeRecordRingHeader *h,uint32_t phase) {
    __atomic_store_n(&h->phase,phase,__ATOMIC_RELEASE);
}
static inline uint32_t PXIeRecordRingConsumed(const PXIeRecordRingControl *c) {
    return __atomic_load_n(&c->consumed,__ATOMIC_ACQUIRE);
}
static inline void PXIeRecordRingAcknowledge(PXIeRecordRingControl *c,uint32_t count) {
    __atomic_store_n(&c->consumed,count,__ATOMIC_RELEASE);
}
static inline void PXIeRecordRingChoose(PXIeRecordRingControl *c,uint32_t policy,uint32_t limit) {
    __atomic_store_n(&c->limit,limit,__ATOMIC_RELAXED);
    __atomic_store_n(&c->policy,policy,__ATOMIC_RELEASE);
}
static inline void PXIeRecordRingOnStop(PXIeRecordRingControl *c,uint32_t action) {
    __atomic_store_n(&c->onStop,action,__ATOMIC_RELEASE);
}
static inline uint32_t PXIeRecordRingStopAction(const PXIeRecordRingControl *c) {
    return __atomic_load_n(&c->onStop,__ATOMIC_ACQUIRE);
}
static inline uint32_t PXIeRecordRingPulse(const PXIeRecordRingControl *c) {
    return __atomic_load_n(&c->heartbeat,__ATOMIC_RELAXED);
}
static inline void PXIeRecordRingBeat(PXIeRecordRingControl *c) {
    __atomic_add_fetch(&c->heartbeat,1u,__ATOMIC_RELAXED);
}
static inline void PXIeRecordRingReport(PXIeRecordRingHeader *h,const PXIeRecordRingStatus *s) {
    const uint32_t next=h->revision+1;
    __atomic_store_n(&h->revision,next,__ATOMIC_RELAXED);
    __atomic_thread_fence(__ATOMIC_RELEASE);
    h->status=*s;
    __atomic_store_n(&h->revision,next+1,__ATOMIC_RELEASE);
}
// Returns zero if the driver was updating the counters. Try again later.
static inline int PXIeRecordRingSnapshot(const PXIeRecordRingHeader *h,PXIeRecordRingStatus *out) {
    const uint32_t before=__atomic_load_n(&h->revision,__ATOMIC_ACQUIRE);
    if (before&1u) return 0;
    *out=h->status;
    __atomic_thread_fence(__ATOMIC_ACQUIRE);
    return __atomic_load_n(&h->revision,__ATOMIC_RELAXED)==before;
}
#ifdef __cplusplus
static_assert(sizeof(PXIeRecordRingReceipt)==256 && sizeof(PXIeRecordRingHeader)<=PXIeRecordRingReceiptOffset &&
              __builtin_offsetof(PXIeRecordRingReceipt,commit)==248 && PXIeRecordRingBytes==261*16384 &&
              PXIeRecordRingControlOffset>=sizeof(PXIeLiveRefControl) &&
              PXIeRecordRingControlOffset+sizeof(PXIeRecordRingControl)<=4096);
#else
_Static_assert(sizeof(PXIeRecordRingReceipt)==256 && sizeof(PXIeRecordRingHeader)<=PXIeRecordRingReceiptOffset &&
               PXIeRecordRingBytes==261*16384,"record ring layout");
#endif
