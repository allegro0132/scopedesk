#pragma once
#include "StreamRing.h"
#include "ModuleRoute.h"

// One ARM, one selected pair, no file. The local sequence is
// [0...edge-1, last, last, head] on every lap. The first window
// of the next lap is the second head. No board seek ever escapes
// the first lap of the original NI read port schedule.
enum {
    PXIeRollingMaxFrames=0x3fffff00u,
    PXIeRollingInfoOffset=2048, PXIeRollingTag=0x524f4c4cu,
    PXIeRollingPairTag=0x52414231u, PXIeRollingDMAOffset=2304,
    PXIeRollingDMATag=0x54444331u,
    PXIeRollingFront=1000, PXIeRollingComplete=18
};
typedef struct PXIeRollingInfo {
    uint64_t api, registry, previous;
    uint32_t method, round, front, centers, ratio, steps;
} PXIeRollingInfo;
typedef struct PXIeRollingPath {
    uint64_t start, ready, end;
    uint32_t ordinal, lap, part, seek, overlap, skip, keep, width;
} PXIeRollingPath;

// Read-only header extension. The producer publishes the capability
// before Running and a complete interval before the corresponding count.
// All times use the same mach_continuous_time microsecond epoch. The
// first and last interior observations are rounded *inward*: lastUS is
// taken before the last incomplete count, firstUS after observing data.
typedef struct PXIeRollingDMA {
    uint64_t issuedUS, firstUS, lastUS, doneUS;
    uint32_t firstBytes, lastBytes, index, bytes;
} PXIeRollingDMA;
// Live shares only the TTC interval format with the rolling transport.
// Kept in the unused part of the read-only CPU descriptor. Each segment
// has a witness and a full window, either of which may straddle a wrap.
enum { PXIeLiveDMAProtocol=1, PXIeLiveDMAPassiveVersion=2, PXIeLiveDMAMax=8,
       PXIeLiveDMAOffset=PXIeLiveBusOffset-448, PXIeLiveGateUS=135000 };
typedef struct {
    uint32_t parked, version, ordinal, count;
    uint64_t releasedUS, entry;
    PXIeRollingDMA slots[PXIeLiveDMAMax];
    uint32_t masterUS[PXIeLiveDMAMax];
} PXIeLiveDMATrace;
static inline uint32_t PXIeLiveParked(const PXIeLiveDMATrace *t) {
    return __atomic_load_n(&t->parked,__ATOMIC_ACQUIRE);
}
static inline void PXIeLivePark(PXIeLiveDMATrace *t,uint32_t ordinal) {
    __atomic_store_n(&t->parked,ordinal,__ATOMIC_RELEASE);
}
static inline uint32_t PXIeLiveWindow(const PXIeLiveDMATrace *t,uint32_t i,PXIeRollingDMA *out) {
    if (!out || !t || i>=t->count || t->count>PXIeLiveDMAMax) return 0;
    *out=t->slots[i];
    return t->masterUS[i];
}
typedef struct PXIeRollingTransfers {
    uint64_t format;
    PXIeRollingDMA slot[PXIeBulkSlots];
} PXIeRollingTransfers;
static inline uint64_t PXIeRollingFormat(uint32_t method) {
    return ((uint64_t)method<<32)|PXIeRollingDMATag;
}
static inline const PXIeRollingTransfers *PXIeRollingTransfersAt(const PXIeRingHeader *h) {
    if (!h || PXIeRingState(h)!=PXIeRingRunning || !h->duo) return NULL;
    return (const PXIeRollingTransfers*)((const uint8_t*)h+PXIeRollingDMAOffset);
}
static inline int PXIeRollingDMAValid(const PXIeRollingDMA *p,uint32_t index,uint32_t width,
                                     uint64_t begin,uint64_t end,uint64_t masterUS) {
    if (!p || p->index!=index || !width || p->bytes!=width || !p->issuedUS ||
        p->issuedUS<begin || p->issuedUS>=p->doneUS || p->doneUS>end ||
        p->doneUS-p->issuedUS>masterUS || masterUS>=30000) return 0;
    if (!p->firstBytes) return !(p->firstUS || p->lastUS || p->lastBytes);
    return p->firstBytes<=p->lastBytes && p->lastBytes<width && p->issuedUS<=p->firstUS &&
        p->firstUS<=p->lastUS && p->lastUS<=p->doneUS;
}
static inline int PXIeRollingProgress(const PXIeRingHeader *h,uint32_t index,PXIeRollingDMA *out) {
    const PXIeRollingTransfers *p=PXIeRollingTransfersAt(h);
    if (!p || !out || p->format!=PXIeRollingFormat(h->duo) ||
        index>=PXIeRollingMaxFrames || PXIeRingCount(h)!=index+1) return 0;
    *out=p->slot[index%PXIeBulkSlots];
    return out->index==index;
}

static inline int PXIeRollingPaired(uint64_t method) {
    return method>=PXIeRollingPair4 && method<=PXIeRollingPair270;
}
// 0 is the standard pair, 1/2 select physical CH 0/1. Never accept an
// arbitrary flag mask or extend a linked-start selector into this space.
static inline uint32_t PXIeRollingInput(uint64_t method) {
    if (method-PXIeRollingCH0D12<=PXIeRollingCH0D9-PXIeRollingCH0D12) return 1;
    if (method-PXIeRollingCH1D12<=PXIeRollingCH1D9-PXIeRollingCH1D12) return 2;
    if (method-PXIeRollingCH0<=PXIeRolling370-PXIeRolling4) return 1;
    if (method-PXIeRollingCH1<=PXIeRolling370-PXIeRolling4) return 2;
    return 0;
}
static inline uint32_t PXIeRollingSingleMethod(uint64_t base,uint32_t input) {
    if (input>1) return 0;
    if (base-PXIeRollingCH0D12<=PXIeRollingCH0D9-PXIeRollingCH0D12)
        return (input ? PXIeRollingCH1D12:PXIeRollingCH0D12)+(uint32_t)(base-PXIeRollingCH0D12);
    if (base<PXIeRolling4 || base>PXIeRolling370) return 0;
    return (input ? PXIeRollingCH1:PXIeRollingCH0)+(uint32_t)(base-PXIeRolling4);
}
static inline uint64_t PXIeRollingBase(uint64_t method) {
    const unsigned input=PXIeRollingInput(method);
    if (method>=PXIeRollingCH0D12)
        return input==2 ? PXIeRollingCH0D12+method-PXIeRollingCH1D12:method;
    return !input ? method:PXIeRolling4+method-(input==1 ? PXIeRollingCH0:PXIeRollingCH1);
}
// In the two-input clock mode a group is one sample of each channel
// and its second ADC code. The wire order stays 02 / 13 throughout.
// Use the programmed integer divisor throughout. A group lasts D * 800 ps,
// so fractional-ns periods must not be rounded to integer nanoseconds.
static inline uint32_t PXIeRollingDivisor(uint64_t method) {
    switch (PXIeRollingBase(method)) {
    case PXIeRollingPair4: case PXIeRolling4: return 2500;
    case PXIeRollingPair20: case PXIeRolling20: return 500;
    case PXIeRollingPair80: case PXIeRolling80: return 125;
    case PXIeRolling125: return 80;
    case PXIeRollingPair200: case PXIeRolling200: return 50;
    case PXIeRollingPair250: case PXIeRolling250: return 40;
    case PXIeRollingPair263: case PXIeRolling263: return 38;
    case PXIeRollingPair270: case PXIeRolling270: return 37;
    case PXIeRollingPair278: case PXIeRolling278: return 36;
    case PXIeRolling370: return 27;
    case PXIeRolling400: return 25;
    case PXIeRolling500: return 20;
    case PXIeRolling667: return 15;
    case PXIeRolling526: return 19;
    case PXIeRolling556: return 18;
    case PXIeRolling588: return 17;
    case PXIeRolling625: return 16;
    case PXIeRollingCH0D12: return 12;
    case PXIeRollingCH0D10: return 10;
    case PXIeRollingCH0D8: return 8;
    case PXIeRollingCH0D9: return 9;
    default: return 0;
    }
}
// For a single input the FPGA packs four successive samples per 64 bits.
// The logical D, the sample spacing and the DMA byte geometry stay fixed.
static inline uint32_t PXIeRollingRatio(uint64_t method) {
    const uint32_t d=PXIeRollingDivisor(method);
    if (!d) return 0;
    return PXIeRollingInput(method) ? (0x01000000u|2*d):(0x02000000u|d);
}
static inline uint32_t PXIeRollingWindowUS(uint64_t method) {
    // The slowest single input needs ~249 ms for the first guarded
    // window. This allowance covers waiting for samples with BME off.
    return PXIeRollingInput(method) && PXIeRollingBase(method)==PXIeRolling4 ? 400000u:(uint32_t)PXIeRollingLeaseUS;
}
static inline int PXIeRollingMapping(uint64_t method) {
    const unsigned d=PXIeRollingDivisor(method);
    if (!d) return -1;
    return d<=50 ? PXIeSweep8M:PXIeSweep512K;
}
static inline uint32_t PXIeRollingBlock(uint64_t method) {
    return PXIeSweepBlock(PXIeRollingMapping(method));
}
static inline uint32_t PXIeRollingLapSize(uint64_t method) {
    const uint32_t block=PXIeRollingBlock(method);
    return block ? PXIeRingStride/block+3:0;
}
static inline uint64_t PXIeRollingRequest(uint32_t round) {
    return round && round<=UINT16_MAX ? ((uint64_t)PXIeRollingTag<<32)|round:0;
}
static inline uint64_t PXIeRollingPairRequest(uint32_t round) {
    return round && round<=UINT16_MAX ? ((uint64_t)PXIeRollingPairTag<<32)|round:0;
}
// Protocol 1: one explicit source port, one addressed member, and a
// bounded fan-out. DriverKit reconstructs the original round request only
// after checking these fields against its private chassis table.
static inline uint64_t PXIeFleetRollingRequest(uint32_t round,uint32_t port,uint32_t source,uint32_t count) {
    if (!round || round>UINT16_MAX || port>255 || source>255 || port==4 || source==4 ||
        count<2 || count>255) return 0;
    return (UINT64_C(0x464c)<<48)|((uint64_t)port<<40)|((uint64_t)source<<32)|((uint64_t)count<<16)|round;
}
// An offer follows the start evidence and the previous CPU acknowledgement.
// Ticket n+1 can admit exactly one DMA at logical index n. At an ordinary
// boundary the host may stop both instead of answering that offer.
static inline int PXIeRollingPermit(const PXIeRingHeader *h,PXIeRingControl *c,
                                    uint64_t method,uint64_t registry,uint32_t index) {
    if (!h || !c || !registry || index>=PXIeRollingMaxFrames || !PXIeRollingPaired(method) ||
        PXIeRingState(h)!=PXIeRingRunning || h->api!=PXIeStampAPI || h->registry!=registry ||
        h->duo!=method || h->divisor!=PXIeRollingDivisor(method) || h->limit!=PXIeRollingMaxFrames ||
        PXIeDuoOffer(h)!=index+1 || PXIeRingCount(h)!=index || PXIeRingCopied(c)!=index ||
        PXIeDuoCancelled(c) || PXIeRingStopping(c)) return 0;
    uint32_t expected=index;
    return __atomic_compare_exchange_n(&c->released,&expected,index+1,0,__ATOMIC_ACQ_REL,__ATOMIC_ACQUIRE);
}
static inline int PXIeRollingAt(uint64_t method,uint32_t index,PXIeRollingPath *out) {
    const uint32_t n=PXIeRollingLapSize(method),block=PXIeRollingBlock(method);
    if (!out || !n || index>=PXIeRollingMaxFrames) return 0;
    const uint32_t j=index%n, lap=index/n;
    const PXIeTurnWindow w=PXIeSweepAt(j,PXIeRollingMapping(method));
    const uint64_t base=(uint64_t)lap*PXIeRingStride;
    const uint32_t width=block+PXIeStreamOverlap;
    if (w.part>PXIeTurnOrdinary || w.seek>PXIeRingStride-width || w.seek%128) return 0;
    out->start=base+w.start;
    out->ready=base+w.ready;
    out->ordinal=j;
    out->lap=lap;
    out->part=w.part;
    out->seek=w.seek;
    out->overlap=!j && lap ? width:w.overlap;
    out->width=width;
    out->skip=w.skip;
    out->keep=w.keep;
    out->end=out->start+w.skip+w.keep;
    return 1;
}
// STOP is legal only after a complete ordinary window. A turn has a
// byte-identical duplicate on BOTH sides before its tail/head is exposed.
static inline int PXIeRollingBoundary(uint64_t method,uint32_t count) {
    PXIeRollingPath p;
    return count && PXIeRollingAt(method,count-1,&p) && p.part==PXIeTurnOrdinary;
}
static inline int PXIeRollingWithin(const PXIeRollingPath *p,uint64_t raw) {
    return p && raw>=p->ready && raw>=p->start && !(raw&63u) &&
        raw-p->start<PXIeRingStride-PXIeStreamGuard;
}
static inline uint32_t PXIeRollingSlotSize(uint64_t method) {
    switch (PXIeRollingMapping(method)) {
    case PXIeSweep512K: return PXIeBulkSlotBytes;
    case PXIeSweep8M: return PXIeEightSlotBytes;
    default: return 0;
    }
}
// Host sees only closed DMA copies. The first eight words are index/seek,
// absolute pre-latch time, post-latch time, 64-bit device cursor, start/end
// of DMA, host credit/input status and the immutable absolute window origin.
// The following 32 words retain the existing transport and wave evidence.
static inline const PXIeRollingInfo *PXIeRollingClock(const PXIeRingHeader *h) {
    return h && PXIeRingCount(h) ?
        (const PXIeRollingInfo*)((const uint8_t*)h+PXIeRollingInfoOffset):NULL;
}
static inline const uint8_t *PXIeRollingRead(const PXIeRingHeader *h,const PXIeRingControl *c,
                                            uint64_t method,uint64_t registry,uint32_t index) {
    const uint32_t bytes=PXIeRollingSlotSize(method), divisor=PXIeRollingDivisor(method);
    if (!h || !c || !registry || !bytes || !divisor || index>=PXIeRollingMaxFrames ||
        PXIeRingState(h)!=PXIeRingRunning || PXIeRingCopied(c)!=index) return NULL;
    const uint32_t count=PXIeRingCount(h);
    if (count<=index || count-index>PXIeBulkSlots || h->api!=PXIeStampAPI ||
        h->registry!=registry || h->divisor!=divisor ||
        h->duo!=(PXIeRollingPaired(method) ? method:0) ||
        (h->duo && (count!=index+1 || PXIeDuoReleased(c)!=count || PXIeDuoOffer(h)!=count ||
                    PXIeDuoCancelled(c) || PXIeRingStopping(c))) ||
        h->limit!=PXIeRollingMaxFrames) return NULL;
    const PXIeRollingInfo *v=PXIeRollingClock(h);
    if (!v || v->registry!=registry || v->api!=h->api || v->method!=method ||
        (v->front&~(h->duo ? 0u:0xc000000u))!=PXIeRollingFront || v->ratio!=PXIeRollingRatio(method) || v->steps!=15 ||
        !PXIeRollingRequest(v->round) || (v->round==1)!=(v->previous==0) ||
        (v->previous&63u)) return NULL;
    return (const uint8_t*)h+PXIeRingPage+(index%PXIeBulkSlots)*bytes;
}
static inline int PXIeRollingAck(PXIeRingControl *c,uint32_t index) {
    if (!c || index>=PXIeRollingMaxFrames || PXIeRingCopied(c)!=index) return 0;
    __atomic_store_n(&c->copied,index+1,__ATOMIC_RELEASE);
    return 1;
}

// Preview tiles use extrema, never the mean of opposing ADC codes.
// One tile covers 256 complete groups. All window lengths, including
// the short tail at a device turn, are exact multiples of this size.
enum { PXIeRollingTileBytes=2048 };
typedef struct PXIeRollingTile {
    int16_t lo0, hi0, lo1, hi1;
    // Host-only history index. 512 codes/input or 1024 on one input.
    int32_t sum0, sum1, squares0, squares1;
    int16_t first0, first1;
} PXIeRollingTile;

static inline void PXIeRollingEnvelopeWidth(const int16_t *src,PXIeRollingTile *tiles,uint32_t count,uint32_t width) {
    for (uint32_t i=0;i<count;++i) {
        int16_t a=INT16_MAX,b=INT16_MIN,c=INT16_MAX,d=INT16_MIN;
        int32_t s=0,t=0,u=0,v=0;
        for (unsigned j=0;j<width*2;j+=2) {
            const int16_t x=src[j],y=src[j+1];
            const int32_t m=x>>6,n=y>>6;
            s+=m; t+=n; u+=m*m; v+=n*n;
            if (x<a) a=x;
            if (x>b) b=x;
            if (y<c) c=y;
            if (y>d) d=y;
        }
        tiles[i].lo0=a/64; tiles[i].hi0=b/64;
        tiles[i].lo1=c/64; tiles[i].hi1=d/64;
        tiles[i].sum0=s; tiles[i].sum1=t;
        tiles[i].squares0=u; tiles[i].squares1=v;
        tiles[i].first0=src[0]>>6; tiles[i].first1=src[1]>>6;
        src+=width*2;
    }
}
static inline void PXIeRollingEnvelope(const int16_t *src,PXIeRollingTile *tiles,uint32_t count) {
    PXIeRollingEnvelopeWidth(src,tiles,count,PXIeRollingTileBytes/4);
}
// Keep physical indexing for scales, triggers and extrema. The inactive
// side of a tile is unused and is never published as a waveform.
static inline void PXIeSingleEnvelopeWidth(const int16_t *src,PXIeRollingTile *tiles,
                                         uint32_t count,uint32_t width,uint32_t input) {
    for (uint32_t i=0;i<count;++i,src+=width) {
        int16_t low=INT16_MAX,high=INT16_MIN;
        int32_t sum=0,squares=0;
        for (uint32_t j=0;j<width;++j) {
            const int16_t x=src[j]>>6;
            if (x<low) low=x;
            if (x>high) high=x;
            sum+=x; squares+=x*x;
        }
        PXIeRollingTile *t=tiles+i;
        t->lo0=input ? 0:low; t->lo1=input ? low:0;
        t->hi0=input ? 0:high; t->hi1=input ? high:0;
        t->sum0=input ? 0:sum; t->sum1=input ? sum:0;
        t->squares0=input ? 0:squares; t->squares1=input ? squares:0;
        t->first0=input ? 0:(src[0]>>6); t->first1=input ? (src[0]>>6):0;
    }
}
static inline void PXIeRollingReduce(const PXIeRollingTile *tiles,uint32_t capacity,
                                     uint32_t offset,uint32_t count,PXIeRollingTile *out,uint32_t width) {
    if (!capacity || offset>=capacity || count>capacity || width>count) return;
    uint32_t p=offset,used=0;
    for (uint32_t i=0;i<width;++i) {
        const uint32_t to=(uint32_t)((uint64_t)(i+1)*count/width);
        PXIeRollingTile x=tiles[p];
        // Reduced display columns carry extrema only.
        x.sum0=x.sum1=x.squares0=x.squares1=0;
        while (used<to) {
            const PXIeRollingTile y=tiles[p];
            if (y.lo0<x.lo0) x.lo0=y.lo0;
            if (y.hi0>x.hi0) x.hi0=y.hi0;
            if (y.lo1<x.lo1) x.lo1=y.lo1;
            if (y.hi1>x.hi1) x.hi1=y.hi1;
            if (++p==capacity) p=0;
            ++used;
        }
        out[i]=x;
    }
}
