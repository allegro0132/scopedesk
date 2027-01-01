#pragma once
#include <stdint.h>
#include "TopazAPI.h"

// CPU-only. The three original words remain at the same offsets.
// For a paired source, the signed host also forwards the receiver's
// readiness time and ordinal before permitting exactly one new arm.
// No writable register, routing word, gain, DMA size or address.
typedef struct {
    uint32_t stop, consumed, renewAfter, permit;
    uint64_t peerReadyUS;
    uint32_t peerOrdinal, peerStopped;
    // The sender may start the idle preflight after both CPU copies
    // have been checked. This word never allows it to export or arm.
    uint32_t prepare;
    // CPU-only rendezvous after STOP and PCI close.
    // Acknowledging this does not grant a DMA address or a trigger.
    uint32_t pairReads, readPermit;
} PXIeLiveRefControl;
enum { PXIeLiveBusOverlapProtocol=1, PXIeLiveBusPassiveDMAProtocol=1,
       PXIeLiveReadDiagnostic=1, PXIeLiveReadPassive=2 };
static inline void PXIeLivePairPassiveReads(PXIeLiveRefControl *c) {
    __atomic_store_n(&c->pairReads,(uint32_t)PXIeLiveReadPassive,__ATOMIC_RELEASE);
}
static inline void PXIeLivePairReads(PXIeLiveRefControl *c) {
    __atomic_store_n(&c->pairReads,1u,__ATOMIC_RELEASE);
}
static inline uint32_t PXIeLiveWantsPairedReads(const PXIeLiveRefControl *c) {
    return __atomic_load_n(&c->pairReads,__ATOMIC_ACQUIRE);
}
static inline void PXIeLivePermitRead(PXIeLiveRefControl *c,uint32_t ordinal) {
    __atomic_store_n(&c->readPermit,ordinal,__ATOMIC_RELEASE);
}
static inline uint32_t PXIeLiveReadPermit(const PXIeLiveRefControl *c) {
    return __atomic_load_n(&c->readPermit,__ATOMIC_ACQUIRE);
}
static inline uint32_t PXIeLiveBusPrepared(const PXIeLiveRefControl *c) {
    return __atomic_load_n(&c->prepare,__ATOMIC_ACQUIRE);
}
static inline void PXIeLiveBusPrepare(PXIeLiveRefControl *c,uint32_t ordinal) {
    __atomic_store_n(&c->prepare,ordinal,__ATOMIC_RELEASE);
}
// RX has already stopped, released its route and published its verified
// quiet header. This token cannot arm or cause a reference on either card.
static inline void PXIeLiveBusClose(PXIeLiveRefControl *c,uint32_t local) {
    __atomic_store_n(&c->peerStopped,local,__ATOMIC_RELEASE);
}
static inline uint32_t PXIeLiveBusClosed(const PXIeLiveRefControl *c) {
    return __atomic_load_n(&c->peerStopped,__ATOMIC_ACQUIRE);
}
enum { PXIeLiveBusLeadUS=250000, PXIeLiveBusReserveUS=300000, PXIeLiveBusMinimumUS=3430000 };
static inline void PXIeLiveBusGrant(PXIeLiveRefControl *c,uint32_t local,uint32_t peer,uint64_t ready) {
    __atomic_store_n(&c->peerReadyUS,ready,__ATOMIC_RELAXED);
    __atomic_store_n(&c->peerOrdinal,peer,__ATOMIC_RELAXED);
    __atomic_store_n(&c->permit,local,__ATOMIC_RELEASE);
}
static inline uint32_t PXIeLiveBusPermit(const PXIeLiveRefControl *c) {
    return __atomic_load_n(&c->permit,__ATOMIC_ACQUIRE);
}
static inline uint64_t PXIeLiveBusPeerTime(const PXIeLiveRefControl *c) {
    return __atomic_load_n(&c->peerReadyUS,__ATOMIC_RELAXED);
}
static inline uint32_t PXIeLiveBusPeerOrdinal(const PXIeLiveRefControl *c) {
    return __atomic_load_n(&c->peerOrdinal,__ATOMIC_RELAXED);
}
static inline void PXIeLiveRefCancel(PXIeLiveRefControl *c) {
    __atomic_store_n(&c->stop,1u,__ATOMIC_RELEASE);
}
static inline int PXIeLiveRefCancelled(const PXIeLiveRefControl *c) {
    return __atomic_load_n(&c->stop,__ATOMIC_ACQUIRE)!=0;
}
static inline uint32_t PXIeLiveRefConsumed(const PXIeLiveRefControl *c) {
    return __atomic_load_n(&c->consumed,__ATOMIC_ACQUIRE);
}
static inline void PXIeLiveRefAcknowledge(PXIeLiveRefControl *c, uint32_t ordinal) {
    __atomic_store_n(&c->consumed,ordinal,__ATOMIC_RELEASE);
}
static inline void PXIeLiveRefRenew(PXIeLiveRefControl *c, uint32_t ordinal) {
    __atomic_store_n(&c->renewAfter,ordinal,__ATOMIC_RELEASE);
}
static inline uint32_t PXIeLiveRefRenewal(const PXIeLiveRefControl *c) {
    return __atomic_load_n(&c->renewAfter,__ATOMIC_ACQUIRE);
}

// Last 80 bytes of the read-only 512 KiB CPU mapping, outside Page.
// The writer may reuse the sample area only after the exact ACK. The
// initial and final settings of a sequence are always idle high impedance.
// Enough room for 2 x 65,536 dual-channel points, their 40-word
// receipt, and the end-of-page publisher. CPU-only, never device DMA.
enum { PXIeLiveRefDataBytes=33*16384, PXIeLiveRefTrailerOffset=PXIeLiveRefDataBytes-80, PXIeLiveRefBatchLimit=4096,
       PXIeLiveRefBatchUS=60000000, PXIeLiveRefAckUS=500000,
       PXIeLiveRefQuickUS=1000, PXIeLiveRefQuickPolls=32, PXIeLiveRefSteadyUS=5000,
       // On a stopped, non-diagnostic Live arm, word 22 carries the
       // counter before STOP and the time of the confirmed snapshot.
       PXIeLiveRefStopTag=0x53544f50u };
// The count can advance while a state-5 sample is being retired. A byte
// cursor can reset only when moving to another record, or on STOP. A
// completed acquisition has no current byte cursor. Addresses and DMA
// credits are never derived from this evidence.
static inline int PXIeLiveRefLateStop(uint32_t slots,uint64_t before,uint64_t after,
                                      uint64_t raw,uint64_t finalRaw,uint64_t bound) {
    if ((slots!=1 && slots!=2) || !after || after>slots || before>after ||
        (before==after && after!=slots) || raw>=bound || finalRaw>=bound ||
        (raw|finalRaw)%8 || (raw && raw<64) || (finalRaw && finalRaw<64)) return 0;
    return (before==slots ? !raw:raw>=64) && (after<slots || !finalRaw);
}
typedef struct {
    uint64_t beganUS, armedUS, observedUS, capturedUS, readUS, publishedUS;
    uint32_t firstOrdinal, readyDelayUS, diagnosticBiasUS, ordinal;
    uint64_t leaseBeganUS;
    uint32_t leaseFirst, renewalOffered;
} PXIeLiveRefTrailer;

// The final 64 bytes before the original trailer stay outside every
// sample payload. The driver publishes readiness while the receiver
// waits in state 5. The ordinary completed ordinal commits the rest.
enum { PXIeLiveBusOffset=PXIeLiveRefTrailerOffset-64 };
typedef struct {
    uint64_t readyUS, counter, peerReadyUS, enabledUS, releasedUS;
    uint32_t readyOrdinal, peerOrdinal, code, enableRead, idleChecks, reserved;
} PXIeLiveBusStamp;
static inline uint32_t PXIeLiveBusReady(const PXIeLiveBusStamp *s) {
    return __atomic_load_n(&s->readyOrdinal,__ATOMIC_ACQUIRE);
}
static inline void PXIeLiveBusPublish(PXIeLiveBusStamp *s,uint32_t ordinal) {
    __atomic_store_n(&s->readyOrdinal,ordinal,__ATOMIC_RELEASE);
}
static inline uint32_t PXIeLiveRefPublished(const PXIeLiveRefTrailer *t) {
    return __atomic_load_n(&t->ordinal,__ATOMIC_ACQUIRE);
}
static inline void PXIeLiveRefPublish(PXIeLiveRefTrailer *t,uint32_t ordinal) {
    __atomic_store_n(&t->ordinal,ordinal,__ATOMIC_RELEASE);
}

static inline uint64_t PXIeLiveRefHold(uint32_t ordinal,uint32_t key,uint32_t tiles) {
    if (!ordinal || ordinal==UINT32_MAX || !key || key>65535 || (tiles!=1 && tiles!=4 && tiles!=16)) return 0;
    return ((uint64_t)(0x5460u|tiles)<<48)|((uint64_t)ordinal<<16)|key;
}

// A bounded group count (in 2048-group units), next ordinal and calibrated
// comparator selection. The diagnostic has a disjoint marker and selector.
static inline uint64_t PXIeLiveRefRequest(uint32_t ordinal,uint32_t key,uint32_t tiles,int diagnostic) {
    if (!ordinal || ordinal==UINT32_MAX || !key || key>65535 ||
        (tiles!=1 && tiles!=4 && tiles!=16) || (diagnostic!=0 && diagnostic!=1)) return 0;
    return ((uint64_t)((diagnostic?0x5360u:0x5260u)|tiles)<<48)|((uint64_t)ordinal<<16)|key;
}

// v6 changes the trailer layout. Reject v4/v5 (55,57) batches before ARM.
// 59 renews passive arms. 56 traverses the complete internal offset once.
// 58 puts both diagnostic DAC moves after ARM. Each test also requires
// the separate disconnected selector.
static inline uint64_t PXIeLiveRefBatch(uint32_t ordinal,uint32_t key,uint32_t tiles,int diagnostic) {
    const uint64_t v=PXIeLiveRefRequest(ordinal,key,tiles,diagnostic);
    return v ? (v&~(UINT64_C(0xff)<<56))|((uint64_t)(diagnostic ? 0x58:0x59)<<56) : 0;
}
static inline uint64_t PXIeLiveRefSpan(uint32_t ordinal,uint32_t key,uint32_t tiles) {
    const uint64_t v=PXIeLiveRefRequest(ordinal,key,tiles,1);
    return v ? (v&~(UINT64_C(0xff)<<56))|(UINT64_C(0x56)<<56):0;
}
// Bits 55:53 formerly always contained 3. A zero position preserves
// this conservative hardware depth. 1..3 select fixed short records with
// the reference at 25, 50, or 75 percent of the returned samples. Four is
// a free position, which travels in the optional route word.
static inline uint64_t PXIeLiveRefPosition(uint64_t ticket,uint32_t quarter) {
    if (!ticket || quarter>PXIeFreePosition || ((ticket>>53)&7)!=3) return 0;
    return ticket+((uint64_t)quarter<<53);
}
// The upper half of the route word. Zero for a preset at full rate, and
// exactly one spelling for every other rate and position.
static inline uint32_t PXIeLiveRefRate(uint32_t divider,uint32_t quarter,uint32_t permille) {
    if (quarter==PXIeFreePosition) return PXIeFreePositionTag|permille<<12|divider;
    return divider==1 ? 0:PXIeDeepRateTag|divider;
}
// Two fixed segments per arm. The disconnected diagnostic can also
// deliberately leave one segment unfinished to prove a clean STOP.
static inline uint64_t PXIeLiveRefPair(uint64_t ticket,int incomplete) {
    const unsigned tag=(unsigned)(ticket>>56), tiles=(unsigned)(ticket>>48)&31u;
    const unsigned position=(unsigned)(ticket>>53)&7u;
    if ((tag!=0x58 && tag!=0x59) || (incomplete && (incomplete!=1 || tag!=0x58)) ||
        (tiles!=1 && tiles!=4 && tiles!=16) || position<4 ||
        ticket!=PXIeLiveRefPosition(PXIeLiveRefBatch((uint32_t)(ticket>>16),
            (uint32_t)ticket&65535u,tiles,tag==0x58),position-3)) return 0;
    return (ticket&~(UINT64_C(0xff)<<56))|((uint64_t)(incomplete ? 0x5c:tag==0x58 ? 0x5b:0x5a)<<56);
}

// Preserve the plain pair tags when no holdoff was requested. Four
// disjoint tags per preset reserve one invalid value and keep passive,
// two-step and one-step diagnostics distinct. No free-form tick count.
static inline uint64_t PXIeLiveRefHoldoff(uint64_t positioned,int incomplete,unsigned preset) {
    const uint64_t pair=PXIeLiveRefPair(positioned,incomplete);
    if (!pair || preset>4) return 0;
    if (!preset) return pair;
    return pair+((uint64_t)(6u+4u*(preset-1u))<<56);
}

// Only an additional word on a fixed-input arm. Leave the analog setting
// and trigger bits in the established request word. Never accept this for
// an output step, a pilot, a relay change, a page read or a commit.
static inline uint64_t PXIeFleetJointRequest(uint32_t slots,uint32_t port,uint32_t source,uint32_t count) {
    if ((slots!=2 && slots!=4 && slots!=8 && slots!=16) || port>255 || source>255 ||
        port==4 || source==4 || count<2 || count>255) return 0;
    return (UINT64_C(0x464a)<<48)|((uint64_t)port<<40)|((uint64_t)source<<32)|((uint64_t)count<<16)|slots;
}

// Isolated disconnected self-test only. The 0x4244 tag cannot turn
// a passive group into a step. Both endpoints require this separate
// request AND the fixed unfiltered CH 0 rising 0 mV (or receive) token.
static inline uint64_t PXIeBufferTestRequest(uint32_t port,uint32_t source) {
    const uint64_t key=PXIeFleetJointRequest(2,port,source,2);
    return key ? key^(UINT64_C(0x040e)<<48):0;
}

// A readout choice only. The base token, sealed timing, step
// authorization and physical membership still require independent checks.
enum { PXIeJointBlockFlag=0x1000 };
static inline uint64_t PXIeJointBlockRequest(uint64_t route) {
    const uint32_t port=(route>>40)&255u,tx=(route>>32)&255u;
    if (!route || (route!=PXIeFleetJointRequest(route&65535u,port,tx,(route>>16)&65535u) &&
                   route!=PXIeBufferTestRequest(port,tx))) return 0;
    return route|PXIeJointBlockFlag;
}
