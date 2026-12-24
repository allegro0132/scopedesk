#pragma once
#include "TopazAPI.h"
#include "TriggerBarrier.h"
#include "StreamFlow.h"
#include "BulkFlow.h"
#include "TomicTables.h"
#include "TomicSense.h"
#include <stddef.h>
#include <stdint.h>

// CPU-only transport. Device addresses, DMA pages and BARs are never mapped.
// Acknowledgements apply to host copies only. They cannot set a board offset,
// submit a DMA address or increase the limit selected before the first ARM.
// Duo tickets only release the next prevalidated operation, in order.
enum {
    PXIeRingMemory=0x5160f002u,
    PXIeRingControlMemory=0x5160f003u,
    PXIeLargeMemory=0x5160f007u,
    PXIeEightMemory=0x5160f008u,
    PXIeRingSlots=64,
    PXIeRingSlotBytes=32768,
    PXIeBulkSlots=PXIeRingSlots/PXIeBulkUnits,
    PXIeBulkSlotBytes=PXIeRingSlotBytes*PXIeBulkUnits,
    PXIeDoubleSlots=PXIeRingSlots/2,
    PXIeDoubleSlotBytes=PXIeRingSlotBytes*2,
    PXIeRingPage=16384,
    PXIeRingBytes=PXIeRingPage+PXIeRingSlots*PXIeRingSlotBytes,
    PXIeLargeSlotBytes=PXIeRingSlotBytes*PXIeLargeUnits,
    PXIeLargeBytes=PXIeRingPage+PXIeBulkSlots*PXIeLargeSlotBytes,
    PXIeEightSlotBytes=PXIeRingSlotBytes*PXIeEightUnits,
    PXIeEightBytes=PXIeRingPage+PXIeBulkSlots*PXIeEightSlotBytes,
    PXIeRingRunning=1, PXIeRingDone=2, PXIeRingRejected=3, PXIeRingNoStart=4,
    PXIeRingWords=40,
    // These locations are inside existing CPU pages. The first record
    // becomes immutable before turn 2. The second is published on stop.
    PXIeRingGatesOffset=64, PXIeRingStartOffset=512, PXIeRingStartWords=32,
    PXIeRingLiveClockOffset=1024,
    PXIeDuoLimitUS=80000,
    PXIeDuoMaxArmGapUS=8000,
    // 0=unused, 1/2=completed independent rounds, 3=shared slots saved, 4=verified front end.
    PXIeRingAfterDepth=3, PXIeRingAfterFront=4, PXIeRingSourceShift=8
};
typedef struct PXIeRingHeader {
    uint64_t api, registry;
    uint32_t state, published, limit, divisor;
    uint64_t summary[16], control[16], trace[16];
    // The prefix above is shared with older single-card readers.
    uint32_t duo, offered;
} PXIeRingHeader;
typedef struct PXIeRingControl {
    uint32_t copied, stop, released, cancel;
    uint32_t calibrationRequest, calibrationActive;
} PXIeRingControl;
typedef struct PXIeRingFrame {
    uint64_t progress[8], link[16], details[16];
    uint64_t data[PXIeStreamWindowBytes/8];
} PXIeRingFrame;
typedef struct PXIeDoubleFrame {
    uint64_t progress[8], link[16], details[16];
    uint64_t data[PXIeDoubleWindowBytes/8];
} PXIeDoubleFrame;
typedef struct PXIeBulkFrame {
    uint64_t progress[8], link[16], details[16];
    uint64_t data[PXIeBulkWindowBytes/8];
} PXIeBulkFrame;
typedef struct PXIeLargeFrame {
    uint64_t progress[8], link[16], details[16];
    uint64_t data[PXIeLargeWindowBytes/8];
} PXIeLargeFrame;
typedef struct PXIeEightFrame {
    uint64_t progress[8], link[16], details[16];
    uint64_t data[PXIeEightWindowBytes/8];
} PXIeEightFrame;

// With the inputs disconnected, both programmed excursions return to
// center. Restrict the threshold to the crossed side, with a 40 mV
// endpoint margin. Both channels use 1 Vpp, 20 MHz, high impedance DC.
static inline unsigned PXIeRingStepChoice(uint64_t tag) {
    const unsigned key=(unsigned)(tag&255);
    return tag==(PXIeRingStepBase|key) && (key==1 || key==2 || key==67 || key==68) ? key:0;
}
// An input wait commits both presets in every frame. Preserve v207 and
// v208 encodings for every old selector. Additional levels use a signed
// index in 1/400 of the active span. This isn't an address or a DAC code.
enum { PXIeRingRangeWaitBase=0x5a000000, PXIeRingRangeWaitAPI=0x516000cb,
       PXIeRingFineWaitBase=0x60000000, PXIeRingFineWaitAPI=0x516000cc };
static inline uint32_t PXIeRingWaitMarker(uint64_t preset,uint64_t key,uint64_t api) {
    PXIeTomicPreset cfg;
    PXIeSenseChoice x;
    PXIeTomicPosition pos;
    if (api<0x516000ca || api>PXIeStampAPI || preset>65535 || !preset ||
        (preset!=1000 && api<PXIeRingRangeWaitAPI) || !key || key>65535 || pxieRecordLevel(key) ||
        !pxieInputFromSweep(key,preset,api,&x,&pos,&cfg) || pos.first || pos.second ||
        pos.acMask || pos.loadMask) return 0;
    if (pxieSenseKeyValid(key,api))
        return (preset==1000 ? PXIeRingWaitBase : PXIeRingRangeWaitBase|((uint32_t)preset<<9)) | (uint32_t)key;
    if (api<PXIeRingFineWaitAPI) return 0;
    const int32_t unit=(int32_t)(cfg.rangeMV*5u/2u);
    if (!unit || x.levelUV%unit) return 0;
    const int32_t step=x.levelUV/unit;
    const uint32_t level=pxieInputSetpoint(cfg.rangeMV,step,x.input,x.rising,api);
    if (!level || (key&~0xc00ull)!=level) return 0;
    return PXIeRingFineWaitBase | ((uint32_t)preset<<12) | ((uint32_t)key&0xc00u) |
           ((uint32_t)(step+100)<<2) | ((1u-x.rising)<<1) | x.input;
}
// The board returns one of two wait intervals in every receipt. Bind
// the interval to the selector even on a timeout with zero DMA frames.
// The high nibbles 5 / 6 remain 40 s, 4 / 7 are reserved for 20 s.
enum { PXIeRingRateWaitAPI=0x516000cd, PXIeRingWait20Flag=0x10000000u };
static inline int PXIeRingFastWaitTag(uint64_t tag) {
    return (tag>>28)==4 || (tag>>28)==7;
}
static inline uint32_t PXIeRingTimedMarker(unsigned selector,uint64_t preset,uint64_t key,uint64_t api) {
    const uint32_t base=PXIeRingWaitMarker(preset,key,api);
    if (selector==PXIeRingWaitForty) return base;
    return selector==PXIeRingWaitTwenty && api>=PXIeRingRateWaitAPI && base ? base^PXIeRingWait20Flag:0;
}
static inline unsigned PXIeRingWaitChoice(uint64_t tag) {
    if (PXIeRingFastWaitTag(tag)) tag^=PXIeRingWait20Flag;
    if (!tag || tag>>32) return 0;
    uint32_t key,preset;
    if ((tag>>28)==(PXIeRingFineWaitBase>>28)) {
        PXIeTomicPreset cfg;
        preset=(uint32_t)((tag>>12)&65535u);
        const uint32_t input=(uint32_t)tag&1u;
        if (!pxieTomicPairMember(preset,PXIeStampAPI,input,&cfg)) return 0;
        const int32_t step=(int32_t)((tag>>2)&255u)-100;
        key=pxieInputSetpoint(cfg.rangeMV,step,input,(tag&2u)==0,PXIeStampAPI);
        if (!key) return 0;
        key|=(uint32_t)tag&0xc00u;
    } else {
        preset=(tag&~511ull)==PXIeRingWaitBase ? 1000u:(uint32_t)((tag>>9)&65535u);
        key=(uint32_t)tag&511u;
    }
    // Round-trip even the old forms to exclude aliases and unused bits.
    return tag==PXIeRingWaitMarker(preset,key,PXIeStampAPI) ? key:0;
}
static inline unsigned PXIeRingWaitPreset(uint64_t tag) {
    if (!PXIeRingWaitChoice(tag)) return 0;
    if (PXIeRingFastWaitTag(tag)) tag^=PXIeRingWait20Flag;
    if ((tag>>28)==(PXIeRingFineWaitBase>>28)) return (uint32_t)((tag>>12)&65535u);
    return (tag&~511ull)==PXIeRingWaitBase ? 1000u:(uint32_t)((tag>>9)&65535u);
}
static inline int PXIeRingPassive(unsigned selector) {
    return selector==PXIeRingWaitForty || selector==PXIeRingWaitTwenty;
}
static inline int PXIeRingGateMatches(unsigned selector,uint64_t tag) {
    return selector==PXIeRingStepForty ? PXIeRingStepChoice(tag)!=0 :
           PXIeRingPassive(selector) ? PXIeRingWaitChoice(tag)!=0 &&
               (selector==PXIeRingWaitTwenty)==PXIeRingFastWaitTag(tag) : !tag;
}
static inline int PXIeDuoStartLimit(unsigned n) {
    return n==PXIeRingFourCount || n==PXIeRingMaxCount || n==PXIeLongFlowLimit;
}
static inline int PXIeDuoGateMethod(unsigned selector) {
    return selector==PXIeRingDuoStepTwenty || selector==PXIeRingDuoGateTwenty || selector==PXIeRingDuoGate150 || selector==PXIeRingDuoGate900;
}
static inline int PXIeDuoPulseMethod(unsigned selector) {
    return selector==PXIeRingDuoStartTwenty || selector==PXIeRingDuoStart150 || selector==PXIeRingDuoStart900;
}
// Echoed in the high request word and in word 29 of both START reports.
// A 20 s or independent request always has zero in these two bits.
static inline uint32_t PXIeDuoProfileBits(unsigned selector) {
    if (selector==PXIeRingDuoStart150 || selector==PXIeRingDuoGate150) return 1u<<24;
    if (selector==PXIeRingDuoStart900 || selector==PXIeRingDuoGate900) return 2u<<24;
    return 0;
}
// In a shared analog wait each endpoint seals its own two presets.
// The A comparator uses the selected member. B has no local comparator,
// so its voltage span does not constrain the source level on A.
// Keep exactly one encoding for the original 1 Vpp / 20 MHz pair.
// The relative key is the same at both endpoints. It specifies a
// channel, polarity, signed count of 1/400 spans and a width selection.
// Translate through the single-input planner, including its rearm limit.
// No comparator code, coupling change or offset can be supplied here.
enum { PXIeDuoRelativeBase=0x1000, PXIeDuoRelativeA=0x10000000, PXIeDuoRelativeB=0x20000000 };
static inline uint32_t PXIeDuoRelativeKey(unsigned input,unsigned rising,int steps,unsigned width) {
    if (input>1 || rising>1 || steps < -100 || steps>100 || width>3) return 0;
    return PXIeDuoRelativeBase | (width<<10) | ((uint32_t)(steps+100)<<2) | ((1u-rising)<<1) | input;
}
static inline uint32_t PXIeDuoRelativeInput(uint64_t key,uint64_t preset,uint64_t api) {
    PXIeTomicPreset active;
    PXIeSenseChoice choice;
    PXIeTomicPosition center;
    if ((key>>12)!=1 || api<PXIeDuoRelativeAPI || api>PXIeStampAPI || preset>65535 ||
        !pxieTomicPreset(pxieTomicSweepMember(preset,api,key&1u),api,&active)) return 0;
    const int32_t steps=(int32_t)((key>>2)&255u)-100;
    uint32_t raw=pxieInputSetpoint(active.rangeMV,steps,key&1u,!(key&2u),api);
    if (!raw) return 0;
    raw|=(uint32_t)key&0xc00u;
    return pxieInputFromSweep(raw,preset,api,&choice,&center,&active) &&
           choice.input==(key&1u) && choice.rising==!(key&2u) ? raw:0;
}
static inline int PXIeDuoRelativeTag(uint64_t tag) {
    return (tag>>28)==1 || (tag>>28)==2;
}
// Same four fixed slopes and pre-biases as the single-card step.
// Reserve a separate key, endpoint pair and complete request word.
static inline unsigned PXIeDuoStepChoice(uint64_t key) {
    return (key>>8)==(PXIeDuoStepBase>>8) ? PXIeRingStepChoice(PXIeRingStepBase|(key&255u)):0;
}
static inline unsigned PXIeDuoStepRole(uint64_t tag) {
    const uint64_t base=tag&~(uint64_t)255;
    if (base!=PXIeDuoStepA && base!=PXIeDuoStepB) return 0;
    return PXIeDuoStepChoice(PXIeDuoStepBase|(tag&255u));
}
enum { PXIeDuoGateA=0x31000000, PXIeDuoGateB=0x32000000 };
static inline uint32_t PXIeDuoGateTag(unsigned source,uint64_t preset,uint64_t key,uint64_t api) {
    if (PXIeDuoStepChoice(key)) {
        if (source>1 || api<PXIeDuoStepAPI || api>PXIeStampAPI || preset!=1000) return 0;
        return (source ? PXIeDuoStepA:PXIeDuoStepB)|(uint32_t)(key&255u);
    }
    if (key>=PXIeDuoRelativeBase) {
        if (source>1 || !PXIeDuoRelativeInput(key,preset,api)) return 0;
        return (source ? PXIeDuoRelativeA:PXIeDuoRelativeB) | ((uint32_t)preset<<12) | ((uint32_t)key&4095u);
    }
    PXIeTomicEdgeChoice x;
    PXIeTomicPreset active;
    if (source>1 || api<PXIeRingGateAPI || api>PXIeStampAPI || preset>65535 ||
        (preset!=1000 && api<PXIeDuoFrontAPI) || !pxieTomicEdgeChoice(key,&x) ||
        !pxieTomicPreset(pxieTomicSweepMember(preset,api,x.input),api,&active) ||
        !pxieTomicSweepMember(preset,api,1-x.input)) return 0;
    const int32_t limit=pxieTomicInternalLimitMV(active.rangeMV);
    if (source && (x.levelMV < -limit || x.levelMV > limit)) return 0;
    const uint32_t prefix=preset==1000 ? (source ? PXIeRingGateSource:PXIeRingGateListener) :
        (source ? PXIeDuoGateA:PXIeDuoGateB) | ((uint32_t)preset<<8);
    return prefix | (uint32_t)key;
}
static inline uint32_t PXIeDuoGatePreset(uint64_t tag,uint64_t api) {
    if (tag>UINT32_MAX || !tag) return 0;
    if (PXIeDuoStepRole(tag)) return api>=PXIeDuoStepAPI && api<=PXIeStampAPI ? 1000:0;
    if (PXIeDuoRelativeTag(tag)) {
        const uint32_t field=(uint32_t)(tag>>12)&65535u;
        return PXIeDuoGateTag((tag>>28)==1,field,PXIeDuoRelativeBase|(tag&4095u),api)==tag ? field:0;
    }
    const uint32_t base=(uint32_t)tag&~255u;
    const unsigned legacy=base==PXIeRingGateSource || base==PXIeRingGateListener;
    const uint32_t preset=legacy ? 1000:(base>>8)&65535;
    const unsigned source=legacy ? base==PXIeRingGateSource:(base&0xff000000u)==PXIeDuoGateA;
    return PXIeDuoGateTag(source,preset,tag&255u,api)==tag ? preset:0;
}
static inline unsigned PXIeDuoGateChoice(uint64_t tag) {
    if (!PXIeDuoGatePreset(tag,PXIeStampAPI)) return 0;
    if (PXIeDuoStepRole(tag)) return PXIeDuoStepBase|(unsigned)(tag&255u);
    return PXIeDuoRelativeTag(tag) ? PXIeDuoRelativeBase|(unsigned)(tag&4095u):(unsigned)(tag&255u);
}
static inline uint32_t PXIeDuoGateRequest(uint64_t tag) {
    const uint32_t preset=PXIeDuoGatePreset(tag,PXIeStampAPI);
    if (preset && PXIeDuoStepRole(tag)) return PXIeDuoStepRequest|(uint32_t)(tag&255u);
    // Keep profile bits 24..25, the preset field and all legacy requests.
    // Bits 26..30 hold key bits 8..12. Bit 31 must remain clear.
    if (preset && PXIeDuoRelativeTag(tag))
        return (PXIeDuoGateChoice(tag)&0x1f00u)<<18 | (preset<<8) | ((uint32_t)tag&255u);
    return !preset ? 0:((preset==1000 ? 0:preset)<<8) | ((uint32_t)tag&255u);
}
static inline uint32_t PXIeDuoGateFromRequest(unsigned source,uint64_t preset,uint32_t request,uint64_t api) {
    if ((request&~255u)==PXIeDuoStepRequest)
        return PXIeDuoGateTag(source,preset,PXIeDuoStepBase|(request&255u),api);
    const unsigned key=(request&255u) | ((request>>18)&0x1f00u);
    const uint32_t tag=PXIeDuoGateTag(source,preset,key,api);
    return tag && PXIeDuoGateRequest(tag)==request ? tag:0;
}
static inline int PXIeDuoSource(uint32_t tag) {
    return tag==PXIeLaunchSource || (PXIeDuoGateChoice(tag) &&
           ((tag>>28)==1 || (tag&~255u)==PXIeDuoStepA || (tag&~255u)==PXIeRingGateSource || (tag&0xff000000u)==PXIeDuoGateA));
}
static inline int PXIeDuoGateMatches(unsigned selector,uint64_t role) {
    return PXIeDuoGateMethod(selector) && PXIeDuoGateChoice(role) &&
           (selector==PXIeRingDuoStepTwenty)==(PXIeDuoStepRole(role)!=0);
}
// An offset changes the allowed analog window on the source. Keep
// thresholds input-referred and bind the independent held settings into
// both start receipts. The listener has no comparator to constrain.
static inline int PXIeDuoGatePositions(uint64_t role,uint64_t held,uint64_t api) {
    const uint32_t preset=PXIeDuoGatePreset(role,api);
    if (!preset) return 0;
    if (!held) return 1;
    PXIeTomicPosition pos;
    if (api<PXIeDuoHeldAPI || !PXIeDuoRelativeTag(role) ||
        !pxieTomicDuoTagValid(held,api) || (held>>10 && api<PXIeDuoLoadAPI) ||
        !pxieTomicRingPosition(preset|(held<<16),api,&pos)) return 0;
    if (!PXIeDuoSource((uint32_t)role)) return 1;
    const unsigned raw=PXIeDuoRelativeInput(PXIeDuoGateChoice(role),preset,api);
    PXIeSenseChoice c;
    PXIeTomicPreset cfg;
    return raw && pxieInputFromSweep(raw|(held<<16),preset,api,&c,&pos,&cfg);
}
static inline int PXIeDuoStartTag(uint32_t tag) {
    return tag==PXIeLaunchSource || tag==PXIeLaunchListener;
}
static inline PXIeBarrier *PXIeDuoStartGates(PXIeRingControl *c) {
    return c ? (PXIeBarrier *)((uint8_t *)c+PXIeRingGatesOffset):NULL;
}
static inline const uint64_t *PXIeDuoStartWords(const PXIeRingHeader *h,unsigned closed) {
    return h && closed<=1 ?
        (const uint64_t *)((const uint8_t *)h+PXIeRingStartOffset)+closed*PXIeRingStartWords:NULL;
}

// Fixed profiles only. Group intervals are exact integer nanoseconds.
static inline int PXIeDuoSelector(unsigned selector) {
    return selector==PXIeRingDuoEight || (selector>=PXIeRingDuoSixteen && selector<=PXIeRingDuoThirty) ||
           selector==PXIeRingDuoTwenty || PXIeDuoPulseMethod(selector) || PXIeDuoGateMethod(selector) || selector==PXIeRingDuo150 ||
           selector==PXIeRingDuoFortyFive || selector==PXIeRingDuo180 || selector==PXIeRingDuo900;
}
static inline int PXIeDuoShape(unsigned divisor,unsigned limit) {
    if (PXIeFlowCount(limit)) return PXIeFlowDeadline(limit,divisor)!=0;
    if (divisor==1250)
        return limit==PXIeRingFourCount || limit==PXIeRingTenCount || limit==PXIeRingMaxCount;
    return (divisor==2500 || divisor==5000 || divisor==6250 || divisor==12500) &&
           (limit==PXIeRingFourCount || limit==PXIeRingMaxCount);
}
// The pair's cooperative stop is a complete logical prefix. A tail
// without both head reads is insufficient even if both cards agree.
static inline int PXIeDuoBoundary(uint32_t limit,uint32_t copied) {
    if (!copied || copied>limit) return 0;
    return PXIeFlowCount(limit) ? PXIeFlowComplete(copied) :
        (limit==PXIeRingFourCount || limit==PXIeRingTenCount || limit==PXIeRingMaxCount);
}
// Front-end positions are restricted to the previously measured four
// checks. Both channels are DC coupled, 1 Mohm, 10 Vpp, 20 MHz.
static inline int PXIeRingClockPoint(unsigned round,uint64_t key) {
    if (!round || round>PXIeRingClockRounds) return 0;
    const int first=round==2 ? -3 : 0;
    const int second=round==3 ? 3 : 0;
    PXIeTomicPosition p;
    return pxieTomicPosition(key,PXIeStampAPI,&p) && !p.acMask &&
           p.preset==pxieTomicLivePreset(10000,20) && p.first==first && p.second==second;
}
static inline unsigned PXIeBulkForLimit(unsigned limit) {
    switch (limit) {
    case PXIeBulk80Count: return PXIeRingBulk80;
    case PXIeBulk100Count: return PXIeRingBulk100;
    case PXIeBulk125Count: return PXIeRingBulk125;
    case PXIeBulk200Count: return PXIeRingBulk200;
    default: return PXIeTurnForLimit(limit);
    }
}
static inline int PXIeBulkMethod(unsigned selector) {
    return (selector>=PXIeRingBulk80 && selector<=PXIeRingBulk200) || PXIeTurnMethod(selector);
}
static inline unsigned PXIeRingPeriodNS(unsigned selector) {
    switch (selector) {
    case PXIeRingLarge250: return 32;
    case PXIeRingLarge333: return 24;
    case PXIeRingEight200: return 40;
    case PXIeRingEight400: case PXIeRingLarge400: return 20;
    case PXIeRingEight500: case PXIeRingLarge500: return 16;
    case PXIeRingEight667: return 12;
    case PXIeRingBulk80: case PXIeRingTurn80: return 100;
    case PXIeRingBulk100: case PXIeRingTurn100: return 80;
    case PXIeRingBulk125: case PXIeRingTurn125: return 64;
    case PXIeRingBulk200: case PXIeRingTurn200: return 40;
    case PXIeRingDoubleOne: case PXIeRingOne: case PXIeRingTwo: case PXIeRingTwelve: case PXIeRingClockFive: return 400;
    case PXIeRingThree: case PXIeRingEighteen: return 600;
    case PXIeRingFortyFive: case PXIeRing180: case PXIeRingDuoFortyFive: case PXIeRingDuo180:
    case PXIeRingFour: case PXIeRingTen: case PXIeRingThirty:
    case PXIeRingDuoFour: case PXIeRingDuoTen: case PXIeRingDuoThirty: return 1000;
    case PXIeRingClockSix: case PXIeRingEight: case PXIeRingSixty: case PXIeRingDuoEight: case PXIeRingDuoSixty: return 2000;
    case PXIeRingClockNine: case PXIeRingSixteen: case PXIeRing120: case PXIeRingDuoSixteen: case PXIeRingDuo120: return 4000;
    case PXIeRingDuoGate150: case PXIeRingDuoGate900: case PXIeRingDuoStart150: case PXIeRingDuoStart900:
    case PXIeRingWaitTwenty: case PXIeRingTwenty: case PXIeRing150: case PXIeRingDuoTwenty: case PXIeRingDuoStepTwenty: case PXIeRingDuoGateTwenty: case PXIeRingDuoStartTwenty: case PXIeRingDuo150: case PXIeRing900: case PXIeRingDuo900: return 5000;
    case PXIeRingWaitForty: case PXIeRingStepForty: case PXIeRingClockFifteen: case PXIeRingForty: case PXIeRing300: case PXIeRingDuoForty: case PXIeRingDuo300: return 10000;
    default: return 0;
    }
}
static inline unsigned PXIeRingDivisor(unsigned selector) {
    return PXIeRingPeriodNS(selector)*5u/4u;
}
static inline unsigned PXIeRingLimit(unsigned selector) {
    switch (selector) {
    case PXIeRingWaitTwenty: case PXIeRingTwenty: case PXIeRingDuoTwenty: case PXIeRingDuoStepTwenty: case PXIeRingDuoGateTwenty: case PXIeRingDuoStartTwenty:
    case PXIeRingFour: case PXIeRingEight: case PXIeRingSixteen:
    case PXIeRingWaitForty: case PXIeRingStepForty: case PXIeRingForty: case PXIeRingDuoEight: case PXIeRingDuoSixteen:
    case PXIeRingDuoForty: case PXIeRingDuoFour: return PXIeRingFourCount;
    case PXIeRingFortyFive: case PXIeRingDuoFortyFive: return PXIeFlowLimit;
    case PXIeRingDuoGate900: case PXIeRingDuoStart900:
    case PXIeRing180: case PXIeRing900: case PXIeRingDuo180: case PXIeRingDuo900: return PXIeLongFlowLimit;
    case PXIeRingClockFive: return PXIeRingClockCount;
    case PXIeRingClockSix: return PXIeClockSixCount;
    case PXIeRingClockNine: return PXIeClockNineCount;
    case PXIeRingClockFifteen: return PXIeClockFifteenCount;
    case PXIeRingLarge250: return PXIeLarge250Count;
    case PXIeRingLarge333: return PXIeLarge333Count;
    case PXIeRingLarge400: return PXIeLarge400Count;
    case PXIeRingLarge500: return PXIeLarge500Count;
    case PXIeRingEight200: return PXIeEight200Count;
    case PXIeRingEight400: return PXIeEight400Count;
    case PXIeRingEight500: return PXIeEight500Count;
    case PXIeRingEight667: return PXIeEight667Count;
    case PXIeRingTurn80: return PXIeTurn80Count;
    case PXIeRingTurn100: return PXIeTurn100Count;
    case PXIeRingTurn125: return PXIeTurn125Count;
    case PXIeRingTurn200: return PXIeTurn200Count;
    case PXIeRingBulk80: return PXIeBulk80Count;
    case PXIeRingBulk100: return PXIeBulk100Count;
    case PXIeRingBulk125: return PXIeBulk125Count;
    case PXIeRingBulk200: return PXIeBulk200Count;
    case PXIeRingDoubleOne: return PXIeDoubleCount;
    case PXIeRingOne: return PXIeRingOneCount;
    case PXIeRingTwo: case PXIeRingThree: return PXIeRingTwoCount;
    case PXIeRingTwelve: case PXIeRingEighteen: return PXIeRingMaxCount;
    case PXIeRingTen: case PXIeRingDuoTen: return PXIeRingTenCount;
    case PXIeRingDuoGate150: case PXIeRingDuoStart150:
    case PXIeRing150: case PXIeRingDuo150:
    case PXIeRingThirty: case PXIeRingSixty: case PXIeRing120:
    case PXIeRing300: case PXIeRingDuoSixty: case PXIeRingDuo120:
    case PXIeRingDuo300: case PXIeRingDuoThirty: return PXIeRingMaxCount;
    default: return 0;
    }
}
// Ordinary single-card captures may use the same clock as the four
// position checks. Keep the selector, limit and divider coupled. The
// passive comparator, shared starts and raw ADC paths have separate proofs.
static inline int PXIeFrontClockShape(unsigned divisor,unsigned limit) {
    const unsigned bulk=PXIeBulkForLimit(limit);
    if (bulk) return divisor==PXIeRingDivisor(bulk);
    if (divisor==500)
        return limit==PXIeDoubleCount || limit==PXIeRingOneCount || limit==PXIeRingTwoCount || limit==PXIeRingMaxCount;
    return (divisor==2500 || divisor==5000 || divisor==12500) &&
        (limit==PXIeRingFourCount || limit==PXIeRingMaxCount);
}
// The startup sequence programs 0x4000 to START. Only these pairs
// can encode the original selector and its later setup readback.
// A pair is evidence only. Neither word is an FPGA command.
static inline unsigned PXIeRingSetupPair(unsigned before,unsigned after) {
    if ((before && before!=2 && before!=0x4000) ||
        (after!=before && after!=0x4000 && !(before==2 && after==0x3c076))) return 0;
    const unsigned code=after==0 ? 1:after==2 ? 2:after==0x4000 ? 3:4;
    return (code<<16)|before;
}
static inline int PXIeFrontClockMethod(unsigned selector) {
    switch (selector) {
    case PXIeRingEight200: case PXIeRingEight400: case PXIeRingEight500: case PXIeRingEight667:
    case PXIeRingLarge250: case PXIeRingLarge333: case PXIeRingLarge400: case PXIeRingLarge500:
    case PXIeRingTurn80: case PXIeRingTurn100: case PXIeRingTurn125: case PXIeRingTurn200:
    case PXIeRingBulk80: case PXIeRingBulk100: case PXIeRingBulk125: case PXIeRingBulk200:
    case PXIeRingDoubleOne: case PXIeRingOne: case PXIeRingTwo: case PXIeRingTwelve:
    case PXIeRingEight: case PXIeRingSixty: case PXIeRingSixteen:
    case PXIeRing120: case PXIeRingForty: case PXIeRing300:
        return PXIeFrontClockShape(PXIeRingDivisor(selector),PXIeRingLimit(selector));
    default: return 0;
    }
}
// In this check the same four biases are visited at each divider, in
// order. No ordinary duration, flow or duo selector enters this family.
static inline unsigned PXIeClockSelectorForLimit(unsigned limit) {
    switch (limit) {
    case PXIeRingClockCount: return PXIeRingClockFive;
    case PXIeClockSixCount: return PXIeRingClockSix;
    case PXIeClockNineCount: return PXIeRingClockNine;
    case PXIeClockFifteenCount: return PXIeRingClockFifteen;
    default: return 0;
    }
}
static inline unsigned PXIeClockRounds(unsigned selector) {
    switch (selector) {
    case PXIeRingClockFive: return PXIeRingClockRounds;
    case PXIeRingClockSix: case PXIeRingClockNine: case PXIeRingClockFifteen: return PXIeClockSweepRounds;
    default: return 0;
    }
}
static inline unsigned PXIeClockPointIndex(unsigned selector,unsigned round) {
    if (!round || round>PXIeClockRounds(selector)) return 0;
    if (selector==PXIeRingClockFive) return round;
    const unsigned expected=round<=4 ? PXIeRingClockSix:round<=8 ? PXIeRingClockNine:PXIeRingClockFifteen;
    return selector==expected ? 1u+(round-1)%PXIeRingClockRounds:0u;
}
static inline int PXIeClockRequest(unsigned selector,unsigned round,uint64_t key) {
    return PXIeRingClockPoint(PXIeClockPointIndex(selector,round),key);
}
static inline uint32_t PXIeRingState(const PXIeRingHeader *h) {
    return h ? __atomic_load_n(&h->state,__ATOMIC_ACQUIRE) : 0;
}
static inline uint32_t PXIeRingCount(const PXIeRingHeader *h) {
    return h ? __atomic_load_n(&h->published,__ATOMIC_ACQUIRE) : 0;
}
// One optional, immutable single-card preview record in the CPU header
// page. Not DMA data, a file header, or a claim that restoration succeeded.
// The producer stores it before the first frame's release publication.
typedef struct PXIeRingLiveClock {
    uint64_t api,registry;
    uint32_t method,limit,divisor,round,frontKey,centers,source,steps,ratio,normalADC;
} PXIeRingLiveClock;

static inline int PXIeReadLiveClock(const PXIeRingHeader *h,uint64_t registry,
                                    unsigned method,PXIeRingLiveClock *out) {
    const unsigned state=PXIeRingState(h);
    if (!out || !registry || !PXIeFrontClockMethod(method) ||
        (state!=PXIeRingRunning && state!=PXIeRingDone)) return 0;
    const unsigned count=PXIeRingCount(h); // acquire the immutable record
    if (!count || count>PXIeRingLimit(method) || h->api!=PXIeStampAPI || h->api<0x516000e2u ||
        h->registry!=registry || h->duo || h->limit!=PXIeRingLimit(method) ||
        h->divisor!=PXIeRingDivisor(method)) return 0;
    const PXIeRingLiveClock *v=(const PXIeRingLiveClock*)((const uint8_t*)h+PXIeRingLiveClockOffset);
    PXIeTomicPosition position;
    if (v->api!=h->api || v->registry!=registry || v->method!=method || v->limit!=h->limit ||
        v->divisor!=h->divisor || v->round<1 || v->round>PXIeRingRounds ||
        (method==PXIeRingEight667 && h->api<PXIeFastAPI) ||
        (PXIeBulkMethod(method) && (h->api<PXIeBulkAPI || v->frontKey!=1000)) ||
        (method==PXIeRingDoubleOne && (h->api<PXIeDoubleAPI || v->frontKey!=1000 || v->round!=1)) ||
        v->source!=PXIeRingAfterFront || v->steps!=15 || v->ratio!=(0x02000000u|h->divisor) ||
        v->normalADC!=PXIeStreamNormalADC || !pxieTomicRingPosition(v->frontKey,h->api,&position)) return 0;
    *out=*v;
    return 1;
}
static inline uint32_t PXIeRingCopied(const PXIeRingControl *c) {
    return c ? __atomic_load_n(&c->copied,__ATOMIC_ACQUIRE) : 0;
}
// Dedicated PFI session. No ring or DMA is mapped alongside this control page.
static inline void PXIePFI1Heartbeat(PXIeRingControl *c) {
    __atomic_add_fetch(&c->copied,1u,__ATOMIC_RELEASE);
}
static inline uint32_t PXIePFI1Active(const PXIeRingControl *c) {
    return __atomic_load_n(&c->released,__ATOMIC_ACQUIRE);
}
// Dedicated words in the unused prefix before the launch gates. An
// explicit token, never an ADC value, requests the local calibration pin.
static inline void PXIeCalibrationRequest(PXIeRingControl *c, int enable) {
    __atomic_store_n(&c->calibrationRequest,enable ? 0x50464931u:0u,__ATOMIC_RELEASE);
}
static inline uint32_t PXIeCalibrationActive(const PXIeRingControl *c) {
    return __atomic_load_n(&c->calibrationActive,__ATOMIC_ACQUIRE);
}
static inline uint32_t PXIeRingStopping(const PXIeRingControl *c) {
    return c ? __atomic_load_n(&c->stop,__ATOMIC_ACQUIRE) : 0;
}
static inline void PXIeRingStop(PXIeRingControl *c) {
    if (c) __atomic_store_n(&c->stop,1u,__ATOMIC_RELEASE);
}
static inline uint32_t PXIeDuoOffer(const PXIeRingHeader *h) {
    return h ? __atomic_load_n(&h->offered,__ATOMIC_ACQUIRE) : 0;
}
static inline uint32_t PXIeDuoReleased(const PXIeRingControl *c) {
    return c ? __atomic_load_n(&c->released,__ATOMIC_ACQUIRE) : 0;
}
static inline uint32_t PXIeDuoCancelled(const PXIeRingControl *c) {
    return c ? __atomic_load_n(&c->cancel,__ATOMIC_ACQUIRE) : 1;
}
static inline void PXIeDuoCancel(PXIeRingControl *c) {
    if (c) __atomic_store_n(&c->cancel,1u,__ATOMIC_RELEASE);
}
// Ticket 1 opens the arm barrier. Ticket n+2 admits only window n.
// The host copies and acknowledges both payloads before starting a new pair.
static inline int PXIeDuoRelease(const PXIeRingHeader *h,PXIeRingControl *c,
                                 uint64_t registry,uint32_t ticket,
                                 uint32_t divisor,uint32_t limit) {
    if (!h || !c || !ticket || !registry || ticket>PXIeLongFlowLimit+1 ||
        PXIeRingState(h)!=PXIeRingRunning || h->api!=PXIeStampAPI || h->registry!=registry ||
        h->duo!=1 || !PXIeDuoShape(divisor,limit) || ticket>limit+1 ||
        h->divisor!=divisor || h->limit!=limit ||
        PXIeDuoOffer(h)!=ticket || PXIeDuoCancelled(c) || PXIeRingStopping(c) ||
        PXIeRingCount(h)!=(ticket>1 ? ticket-2:0) || PXIeRingCopied(c)!=PXIeRingCount(h)) return 0;
    uint32_t expected=ticket-1;
    return __atomic_compare_exchange_n(&c->released,&expected,ticket,0,__ATOMIC_ACQ_REL,__ATOMIC_ACQUIRE);
}
static inline const PXIeRingFrame *PXIeRingRead(const PXIeRingHeader *h,const PXIeRingControl *c,
                                               uint64_t registry,uint32_t expected,uint32_t index) {
    const uint32_t state=PXIeRingState(h);
    if (!h || !c || !registry || (state!=PXIeRingRunning && state!=PXIeRingDone) ||
        h->api!=PXIeStampAPI || h->registry!=registry || h->limit!=expected || !expected || expected==PXIeDoubleCount || PXIeBulkForLimit(expected) ||
        (expected>PXIeRingMaxCount && !PXIeFlowCount(expected)) || index>=expected || PXIeRingCopied(c)!=index) return NULL;
    const uint32_t total=PXIeRingCount(h);
    if (total>expected || total<=index || total-index>PXIeRingSlots) return NULL;
    const uint8_t *base=(const uint8_t *)h + PXIeRingPage;
    const PXIeRingFrame *f=(const PXIeRingFrame *)(base+(index%PXIeRingSlots)*PXIeRingSlotBytes);
    if (h->duo && (h->duo!=1 || !PXIeDuoShape(h->divisor,expected))) return NULL;
    if (PXIeFlowCount(expected) && !PXIeFlowDeadline(expected,h->divisor)) return NULL;
    const uint32_t seek=PXIeFlowCount(expected) ? PXIeFlowSeek(index):index*PXIeStreamBlockBytes;
    return f->progress[0]==(((uint64_t)seek<<32)|index) ? f : NULL;
}
static inline const uint8_t *PXIeBulkSlot(const PXIeRingHeader *h,const PXIeRingControl *c,
                                           uint64_t registry,unsigned selector,uint32_t index,uint64_t storage) {
    if (!h || !c || !registry || !PXIeBulkMethod(selector)) return NULL;
    const uint32_t state=PXIeRingState(h),expected=PXIeRingLimit(selector);
    if ((state!=PXIeRingRunning && state!=PXIeRingDone) ||
        h->api!=PXIeStampAPI || h->api<PXIeBulkAPI || h->registry!=registry || h->duo ||
        h->divisor!=PXIeRingDivisor(selector) || h->limit!=expected || index>=expected ||
        PXIeRingCopied(c)!=index) return NULL;
    const uint32_t total=PXIeRingCount(h);
    if (total>expected || total<=index || total-index>PXIeBulkSlots) return NULL;
    const uint8_t *base=(const uint8_t *)h+PXIeRingPage;
    const int large=PXIeLargeMethod(selector);
    const int eight=large==PXIeSweep8M;
    const uint32_t bytes=eight ? PXIeEightBytes:large ? PXIeLargeBytes:PXIeRingBytes;
    if (storage!=bytes || (selector==PXIeRingEight667 && h->api<PXIeFastAPI) ||
        (large && h->api<(eight ? PXIeEightAPI:PXIeLargeAPI))) return NULL;
    const uint8_t *f=base+(index%PXIeBulkSlots)*(eight ? PXIeEightSlotBytes:large ? PXIeLargeSlotBytes:PXIeBulkSlotBytes);
    const uint32_t seek=PXIeTurnMethod(selector) ? PXIeSweepAt(index,large).seek:index*PXIeBulkBlockBytes;
    uint64_t tag;
    __builtin_memcpy(&tag,f,sizeof(tag));
    return tag==(((uint64_t)seek<<32)|index) ? f : NULL;
}
static inline const PXIeBulkFrame *PXIeBulkRead(const PXIeRingHeader *h,const PXIeRingControl *c,
                                                uint64_t registry,unsigned selector,uint32_t index) {
    return (const PXIeBulkFrame *)PXIeBulkSlot(h,c,registry,selector,index,PXIeRingBytes);
}
// The wide layout consumes the same wired CPU storage. Never let a narrow
// reader infer a frame address from an untrusted or ambiguous slot size.
static inline const PXIeDoubleFrame *PXIeDoubleRead(const PXIeRingHeader *h,const PXIeRingControl *c,
                                                    uint64_t registry,uint32_t index) {
    const uint32_t state=PXIeRingState(h);
    if (!h || !c || !registry || (state!=PXIeRingRunning && state!=PXIeRingDone) ||
        h->api!=PXIeStampAPI || h->api<PXIeDoubleAPI || h->registry!=registry || h->duo ||
        h->divisor!=500 || h->limit!=PXIeDoubleCount || index>=PXIeDoubleCount || PXIeRingCopied(c)!=index)
        return NULL;
    const uint32_t total=PXIeRingCount(h);
    if (total>PXIeDoubleCount || total<=index || total-index>PXIeDoubleSlots) return NULL;
    const uint8_t *base=(const uint8_t *)h + PXIeRingPage;
    const PXIeDoubleFrame *f=(const PXIeDoubleFrame *)(base+(index%PXIeDoubleSlots)*PXIeDoubleSlotBytes);
    const uint32_t seek=index*PXIeDoubleBlockBytes;
    return f->progress[0]==(((uint64_t)seek<<32)|index) ? f : NULL;
}
// The sole reader releases the slot only after making an independent copy.
static inline int PXIeRingAcknowledge(PXIeRingControl *c,uint32_t index) {
    if (!c || index>=PXIeLongFlowLimit || PXIeRingCopied(c)!=index) return 0;
    __atomic_store_n(&c->copied,index+1,__ATOMIC_RELEASE);
    return 1;
}
#ifdef __cplusplus
namespace topaz::stream {
static_assert(offsetof(PXIeLargeFrame,data)==8*PXIeRingWords && sizeof(PXIeLargeFrame)<=PXIeLargeSlotBytes);
static_assert(PXIeLargeBytes==PXIeRingPage+4u*2097152u);
static_assert(offsetof(PXIeEightFrame,data)==8*PXIeRingWords && sizeof(PXIeEightFrame)<=PXIeEightSlotBytes);
static_assert(PXIeEightBytes==PXIeRingPage+4u*8388608u);
static_assert(offsetof(PXIeBulkFrame,data)==8*PXIeRingWords && sizeof(PXIeBulkFrame)<=PXIeBulkSlotBytes);
static_assert(PXIeBulkSlots==4 && PXIeBulkSlots*PXIeBulkSlotBytes==PXIeRingBytes-PXIeRingPage);
static_assert(PXIeBulkMaxCount*PXIeBulkBlockBytes+PXIeStreamOverlap+PXIeStreamGuard<256000000);
static_assert(sizeof(PXIeRingHeader)<=PXIeRingPage && sizeof(PXIeRingControl)<=PXIeRingPage);
static_assert(offsetof(PXIeRingFrame,data)==8*PXIeRingWords && sizeof(PXIeRingFrame)<=PXIeRingSlotBytes);
static_assert(offsetof(PXIeDoubleFrame,data)==8*PXIeRingWords && sizeof(PXIeDoubleFrame)<=PXIeDoubleSlotBytes);
static_assert(PXIeDoubleSlots*PXIeDoubleSlotBytes==PXIeRingSlots*PXIeRingSlotBytes &&
              PXIeDoubleCount*PXIeDoubleBlockBytes==PXIeRingOneCount*PXIeStreamBlockBytes);
static_assert(__atomic_always_lock_free(sizeof(uint32_t),nullptr));
static_assert(PXIeRingFour>PXIeStreamFirst+PXIeStreamBlocks*PXIeStreamSelectorStride &&
              PXIeRingLast<PXIeCrossWaveBank);
static_assert(PXIeRingMaxCount*PXIeStreamBlockBytes+PXIeStreamOverlap+PXIeStreamGuard<
              PXIeRingDeadlineUS*8 && PXIeRingDeadlineUS*8<PXIeRingStride-PXIeStreamGuard);

static_assert(sizeof(PXIeRingHeader)<=PXIeRingStartOffset &&
              PXIeRingStartOffset+2*PXIeRingStartWords*sizeof(uint64_t)<=PXIeRingLiveClockOffset &&
              PXIeRingLiveClockOffset%alignof(PXIeRingLiveClock)==0 && sizeof(PXIeRingLiveClock)==56 &&
              PXIeRingLiveClockOffset+sizeof(PXIeRingLiveClock)<=PXIeRingPage &&
              sizeof(PXIeRingControl)<=PXIeRingGatesOffset &&
              PXIeRingGatesOffset+6*sizeof(PXIeBarrier)<=PXIeRingPage &&
              PXIeRingStartOffset%8==0 && PXIeRingGatesOffset%8==0);
struct Producer {
    PXIeRingHeader *header=nullptr;
    PXIeRingControl *control=nullptr;
    unsigned next=0, acknowledged=0, highWater=0;
    // An early stop may advance acknowledged between two publications.
    // Keep the value actually recorded on the last released frame.
    unsigned publishedAck=0;
    bool stopping=false,duo=false;
    // Established only by the DriverKit descriptor allocation. A large
    // window cannot be published through a previous 512 KiB slot layout.
    int largeMapping=PXIeSweep512K;
    uint32_t granted=0,heldTag=0,liveClockMethod=0;
    // These fields are private to this fresh client. They are never read
    // from the two host-visible pages.
    unsigned duoPrior=0,duoStop=0,priorTurn=0;
    uint64_t armedAt=0,armReturned=0;

    // An allowed divisor and length can still belong to another request.
    // Bind both fields to the accepted selector throughout the lease.
    unsigned pairedSelector=0,flowSelector=0;
    uint32_t launchTag=0,stepTag=0,stepSelector=0;
    uint64_t stepProof[3]{};
    bool stepShape() const {
        // A 20 s wait has exactly the same number of windows as a 40 s
        // wait. Retain the selector outside the shared memory.
        return header && stepTag && PXIeRingGateMatches(stepSelector,stepTag) &&
            !duo && !launchTag && !heldTag && !header->duo && header->limit==PXIeRingFourCount &&
            header->divisor==PXIeRingDivisor(stepSelector) &&
            !pairedSelector && !flowSelector && !armedAt && !armReturned;
    }
    bool gateQuiet=false;
    bool gateMode() const {return PXIeDuoGateMethod(pairedSelector);}
    bool gateExpired() const {
        return gateMode() && gateQuiet && launched && pairMatches() &&
            PXIeDuoGatePositions(launchTag,heldTag,PXIeStampAPI) && !stepTag && !stepSelector && granted==1 &&
            !next && !acknowledged && !publishedAck && !highWater && !stopping &&
            control && !PXIeRingStopping(control) && !PXIeRingCopied(control) &&
            PXIeDuoReleased(control)==1 && !PXIeDuoCancelled(control) &&
            PXIeDuoOffer(header)==1 && !PXIeRingCount(header);
    }
    bool waitExpired() const {
        if (gateMode()) return gateExpired();
        return PXIeRingWaitChoice(stepTag) && stepShape() && uint32_t(stepProof[0])==stepTag &&
            stepProof[1] && stepProof[2]>=40000 && stepProof[2]<=stepProof[0]>>32 &&
            (stepProof[0]>>32)<PXIeComparatorLimitUS && !next && !acknowledged && !publishedAck && !highWater &&
            !stopping && control && !PXIeRingStopping(control) && !PXIeRingCopied(control) &&
            !PXIeDuoReleased(control) && !PXIeDuoCancelled(control) && !PXIeDuoOffer(header) && !PXIeRingCount(header);
    }
    bool stepReady() const {
        return stepShape() && uint32_t(stepProof[0])==stepTag && stepProof[0]>>32 &&
            stepProof[1] && (stepProof[2]>>32)>=64 && uint32_t(stepProof[2])>(stepProof[0]>>32);
    }
    bool launched=false,launchClosed=false;
    // Only the service assigns a role from the immutable PCI identity.
    // No identity, address, role or trigger field is read from user pages.
    bool startMode() const {return PXIeDuoPulseMethod(pairedSelector) || gateMode();}
    bool roleOK() const {return gateMode() ? PXIeDuoGateMatches(pairedSelector,launchTag):startMode() ? PXIeDuoStartTag(launchTag):!launchTag;}
    bool startFresh() const {
        if (!startMode()) return !launchTag;
        if (!control || !header || !roleOK() || launched || launchClosed || gateQuiet) return false;
        auto p=PXIeDuoStartGates(control);
        for (unsigned i=0;i<6;++i) if (PXIeWaiting(p+i) || PXIeReleased(p+i)) return false;
        for (unsigned j=0;j<2;++j) {
            auto words=PXIeDuoStartWords(header,j);
            for (unsigned i=0;i<PXIeRingStartWords;++i) if (words[i]) return false;
        }
        return true;
    }
    template<class Receipt> bool saveStart(const Receipt &e,bool closed) {
        if (!startMode() || !pairMatches() || launched!=closed || launchClosed || !e.ok(!closed) ||
            e.source!=bool(PXIeDuoSource(launchTag)) || armedAt!=e.arm || armReturned!=e.armed ||
            e.marker!=(gateMode()?launchTag:0u) ||
            (gateMode()?e.streamSetup!=UINT32_MAX:!e.setupWord()) ||
            (gateMode() && !PXIeDuoGatePositions(launchTag,heldTag,PXIeStampAPI)) ||
            (closed ? (e.expired!=gateQuiet || (gateQuiet ? !gateExpired():!next)):next!=0)) return false;
        if (!closed) gateQuiet=e.expired;
        auto *words=reinterpret_cast<uint64_t *>(reinterpret_cast<uint8_t *>(header)+
                    PXIeRingStartOffset)+unsigned(closed)*PXIeRingStartWords;
        e.encode(header->registry,words);
        words[29]|=PXIeDuoProfileBits(pairedSelector);
        if (gateMode()) words[29]|=uint64_t(heldTag)<<48;
        if (closed) launchClosed=true;
        else launched=true;
        return true;
    }
    bool flowMatches() const {
        // A circular paired lease must be one and the same request.
        // Never combine independent single and paired selectors.
        return header && header->api==PXIeStampAPI && header->duo==unsigned(duo) &&
            bool(PXIeDuoSelector(flowSelector))==duo &&
            pairedSelector==(duo ? flowSelector:0u) &&
            PXIeFlowSelector(flowSelector) && header->limit==PXIeRingLimit(flowSelector) &&
            header->divisor==PXIeRingDivisor(flowSelector);
    }
    bool pairMatches() const {
        return duo && header && roleOK() && header->duo==1 && header->api==PXIeStampAPI &&
            flowSelector==(PXIeFlowSelector(pairedSelector) ? pairedSelector:0u) &&
            PXIeDuoSelector(pairedSelector) && header->divisor==PXIeRingDivisor(pairedSelector) &&
            header->limit==PXIeRingLimit(pairedSelector) && PXIeDuoShape(header->divisor,header->limit);
    }

    // Called with PCI command 2 and no active DMA. There is no MMIO in
    // this loop. Stale, repeated and future tickets cannot grant a read.
    template<class Timer,class Online>
    bool awaitTurn(unsigned ticket,Timer &timer,Online online) {
        if (!duo || ticket!=granted+1 || !pairMatches() || launchClosed ||
            (ticket==1 ? launched : launched!=startMode()) ||
            ticket>header->limit+1 || !control || !online() || PXIeRingState(header)!=PXIeRingRunning ||
            PXIeDuoOffer(header)!=granted || PXIeDuoReleased(control)!=granted ||
            PXIeDuoCancelled(control)) return false;
        const auto entered=timer.nowUS();
        __atomic_store_n(&header->offered,ticket,__ATOMIC_RELEASE);
        for (unsigned poll=0;poll<=PXIeDuoLimitUS/100;++poll) {
            const auto turn=PXIeDuoReleased(control);
            if (!online() || timer.nowUS()-entered>=PXIeDuoLimitUS || PXIeDuoCancelled(control) ||
                (turn!=ticket && turn!=granted) || !available(next)) return false;
            if (stopping) return ticket>2 && PXIeDuoBoundary(header->limit,next) &&
                acknowledged==next && turn==granted;
            if (turn==ticket) {
                if (acknowledged!=next) return false;
                granted=ticket;
                return true;
            }
            timer.delayUS(100);
        }
        return false;
    }
    bool completeDuo() const {
        if (gateQuiet) return gateExpired() && launchClosed && armedAt &&
            armReturned>=armedAt && armReturned-armedAt<PXIeDuoMaxArmGapUS;
        return !duo || (next && pairMatches() && launched==startMode() && launchClosed==startMode() &&
            PXIeDuoBoundary(header->limit,next) && granted==next+1 &&
            armedAt && armReturned>=armedAt && armReturned-armedAt<PXIeDuoMaxArmGapUS &&
            highWater==1 && publishedAck==next-1 && header->duo==1 && control &&
            PXIeDuoReleased(control)==granted && !PXIeDuoCancelled(control));
    }

    bool begin(uint64_t id,unsigned selector,uint32_t role=0,uint32_t stimulus=0) {
        const auto n=PXIeRingLimit(selector);
        if (largeMapping!=PXIeLargeMethod(selector) ||
            (PXIeDuoGateMethod(selector) ? !PXIeDuoGateMatches(selector,role):
            PXIeDuoPulseMethod(selector) ? !PXIeDuoStartTag(role):role!=0) || gateQuiet ||
            !PXIeRingGateMatches(selector,stimulus) ||
            stepTag || stepSelector || stepProof[0] || stepProof[1] || stepProof[2] ||
            launchTag || launched || launchClosed || duoPrior || duoStop || priorTurn ||
            !id || !n || !header || !control || next || PXIeRingState(header) ||
            PXIeRingCount(header) || PXIeRingCopied(control) || PXIeRingStopping(control) ||
            PXIeDuoReleased(control) || PXIeDuoCancelled(control) || PXIeDuoOffer(header) ||
            header->duo || pairedSelector || flowSelector || duo || granted || armedAt || armReturned) return false;
        duo=PXIeDuoSelector(selector);
        if (duo) pairedSelector=selector;
        launchTag=role;
        stepTag=stimulus;
        stepSelector=stimulus ? selector:0;
        if (!startFresh()) return false;
        if (PXIeFlowSelector(selector)) flowSelector=selector;
        liveClockMethod=PXIeFrontClockMethod(selector) ? selector:0;
        header->duo=duo;
        header->api=PXIeStampAPI;
        header->registry=id;
        header->limit=n;
        header->divisor=PXIeRingDivisor(selector);
        __atomic_store_n(&header->state,PXIeRingRunning,__ATOMIC_RELEASE);
        return true;
    }
    // Called with the first verified, closed window, before publish().
    // The entire allocation was cleared at mapping creation. Other modes
    // leave this area untouched and cannot supply scale evidence.
    void liveClock(unsigned round,unsigned key,unsigned centers,unsigned steps,unsigned ratio) {
        if ((PXIeBulkMethod(liveClockMethod) && (key!=1000 || !round || round>PXIeRingRounds)) ||
            (liveClockMethod==PXIeRingDoubleOne && (round!=1 || key!=1000)) ||
            !liveClockMethod || next || duo || flowSelector || stepTag || launchTag || !header ||
            !PXIeFrontClockMethod(liveClockMethod) || (key>>16)!=heldTag ||
            header->limit!=PXIeRingLimit(liveClockMethod) || header->divisor!=PXIeRingDivisor(liveClockMethod) ||
            steps!=15 || ratio!=(0x02000000u|header->divisor) || PXIeRingCount(header)) return;
        auto v=reinterpret_cast<PXIeRingLiveClock*>(reinterpret_cast<uint8_t*>(header)+PXIeRingLiveClockOffset);
        *v={header->api,header->registry,liveClockMethod,header->limit,header->divisor,round,key,centers,
            PXIeRingAfterFront,steps,ratio,PXIeStreamNormalADC};
    }
    enum class Credit { invalid, pending, ready };
    // A valid full bulk queue may be observed while pacing. It is never
    // itself permission to perform a DMA or overwrite the next slot.
    Credit credit(unsigned index) {
        const bool bulk=PXIeBulkMethod(liveClockMethod);
        if (!header || PXIeRingState(header)!=PXIeRingRunning || !control || index!=next ||
            largeMapping!=PXIeLargeMethod(liveClockMethod) ||
            bool(PXIeBulkForLimit(header->limit))!=bulk ||
            (bulk && (duo || flowSelector || stepTag || launchTag || heldTag || header->duo ||
                header->divisor!=PXIeRingDivisor(liveClockMethod) || header->api<PXIeBulkAPI ||
                header->limit!=PXIeRingLimit(liveClockMethod))) ||
            index>=header->limit || (header->limit==PXIeDoubleCount)!=(liveClockMethod==PXIeRingDoubleOne) ||
            (liveClockMethod==PXIeRingDoubleOne && (duo || flowSelector || stepTag || launchTag || heldTag ||
                header->duo || header->divisor!=500 || header->api<PXIeDoubleAPI)) ||
            (flowSelector ? !flowMatches() : (header->limit>PXIeRingMaxCount || index>=PXIeRingMaxCount)) ||
            (stepTag && !stepShape()) || (duo && !pairMatches())) return Credit::invalid;
        const unsigned ack=PXIeRingCopied(control), stop=PXIeRingStopping(control);
        if (ack<acknowledged || ack>next || stop>1 || (stopping && !stop)) return Credit::invalid;
        acknowledged=ack;
        stopping=stop;
        const unsigned slots=bulk ? PXIeBulkSlots:
            liveClockMethod==PXIeRingDoubleOne ? PXIeDoubleSlots:PXIeRingSlots;
        if (next-ack<slots) return Credit::ready;
        return bulk && next-ack==slots ? Credit::pending:Credit::invalid;
    }
    bool available(unsigned index) {return credit(index)==Credit::ready;}
    template<class Block,class Point>
    bool publish(unsigned index,const Block &block,const Point &point) {
        if (!available(index) || (stepTag && !stepReady()) || (duo && (stopping || !armedAt || armReturned<armedAt ||
            granted!=index+2 || acknowledged!=index || PXIeDuoCancelled(control) ||
            PXIeDuoReleased(control)!=granted))) return false;
        auto *base=reinterpret_cast<uint8_t *>(header)+PXIeRingPage;
        constexpr bool wide=sizeof(block.wave.payload)==PXIeDoubleWindowBytes;
        constexpr int large=sizeof(block.wave.payload)==PXIeEightWindowBytes ? PXIeSweep8M:
                            sizeof(block.wave.payload)==PXIeLargeWindowBytes ? PXIeSweep2M:PXIeSweep512K;
        constexpr bool bulk=large || sizeof(block.wave.payload)==PXIeBulkWindowBytes;
        static_assert(wide || bulk || sizeof(block.wave.payload)==PXIeStreamWindowBytes);
        if (largeMapping!=large || bulk!=bool(PXIeBulkMethod(liveClockMethod)) ||
            (bulk && block.wave.seek!=(PXIeTurnMethod(liveClockMethod) ? PXIeSweepAt(index,large).seek:index*PXIeBulkBlockBytes))) return false;
        if (wide!=(liveClockMethod==PXIeRingDoubleOne) ||
            (wide && block.wave.seek!=index*PXIeDoubleBlockBytes)) return false;
        auto *f=[&]{
            if constexpr (large==PXIeSweep8M) return reinterpret_cast<PXIeEightFrame *>(base+(index%PXIeBulkSlots)*PXIeEightSlotBytes);
            else if constexpr (large) return reinterpret_cast<PXIeLargeFrame *>(base+(index%PXIeBulkSlots)*PXIeLargeSlotBytes);
            else if constexpr (bulk) return reinterpret_cast<PXIeBulkFrame *>(base+(index%PXIeBulkSlots)*PXIeBulkSlotBytes);
            else if constexpr (wide) return reinterpret_cast<PXIeDoubleFrame *>(base+(index%PXIeDoubleSlots)*PXIeDoubleSlotBytes);
            else return reinterpret_cast<PXIeRingFrame *>(base+(index%PXIeRingSlots)*PXIeRingSlotBytes);
        }();
        f->progress[0]=(uint64_t(block.wave.seek)<<32)|index;
        f->progress[1]=(uint64_t(block.end)<<32)|block.begin;
        point.report(f->progress+2);
        publishedAck=acknowledged;
        f->progress[5]=(uint64_t(stepTag ? stepTag:launchTag)<<32)|publishedAck;
        f->progress[6]=stepTag ? stepProof[1]:armedAt;
        f->progress[7]=stepTag ? stepProof[2]:armReturned;
        block.wave.meta(f->link);
        block.wave.details(f->details);
        // The driver owns the source. The read-only ring is a separate
        // allocation and becomes visible only after the release below.
        static_assert(sizeof(f->data)==sizeof(block.wave.payload));
        __builtin_memcpy(f->data,block.wave.payload,sizeof(f->data));
        ++next;
        if (next-acknowledged>highWater) highWater=next-acknowledged;
        __atomic_store_n(&header->published,next,__ATOMIC_RELEASE);
        return true;
    }
    void finish(bool accepted) {
        if (PXIeRingState(header)!=PXIeRingRunning) return;
        if (accepted && waitExpired() && !PXIeRingCount(header) && !PXIeRingCopied(control)) {
            __atomic_store_n(&header->state,PXIeRingNoStart,__ATOMIC_RELEASE);
            return;
        }
        const bool ok=accepted && next && completeDuo() && (next==header->limit || stopping);
        __atomic_store_n(&header->state,ok?PXIeRingDone:PXIeRingRejected,__ATOMIC_RELEASE);
    }
};
// Only the signed connection that drained a successful recording can
// close its round. A new client gets new zeroed memory. There is no reset
// method, and a missing receipt consumes the remaining rounds in this bind.
struct Journal {
    unsigned attempted=0,closed=0,previous=0,source=0;
    // Kept only in the driver. Never truncate a multi-GiB stop to fit
    // a bounded recording or let it arm any of the finite selectors.
    uint64_t rollingStop=0;
    bool rollingReady() const {
        return rollingStop>=64 && !(rollingStop&63u) && closed && attempted==closed &&
            closed<UINT16_MAX && source==PXIeRingAfterFront && !previous &&
            !frontClock && !fullTurn && !paired && !circular && !stepTag && !stepSelector;
    }
    bool paired=false,circular=false;
    bool duoSeries=false;
    uint64_t duoRegistry=0;
    uint32_t launchTag=0,stepTag=0,stepSelector=0;
    unsigned clockSelector=0,frontClock=0,fullTurn=0;
    unsigned flowSelector=0;
    uint32_t heldTag=0;

    static constexpr unsigned sequence(unsigned from,unsigned round) {
        return (from<<PXIeRingSourceShift)|round;
    }
    static_assert(PXIeRingRounds<(1u<<PXIeRingSourceShift));
    bool accepts(unsigned from) const {
        return from<=PXIeRingAfterFront && (closed ? from==source : source==0);
    }

    static constexpr bool possible(unsigned round,unsigned position) {
        return round<=PXIeRingRounds && (round ? (position>=64+PXIeStreamWindowBytes+PXIeStreamGuard &&
            position<PXIeRingStride && !(position&63)) : !position);
    }
    static bool baseline(bool turns,unsigned round,unsigned position,unsigned method) {
        if (!method) return possible(round,position);
        return turns && round && round<PXIeRingRounds && PXIeTurnTerminal(method,position);
    }
    bool ready() const {
        // Early 4 s stops are terminal, even before the first rollover.
        const bool turns=PXIeTurnMethod(frontClock);
        return !rollingStop && (!turns || (fullTurn==frontClock && source==PXIeRingAfterFront)) &&
            frontClock!=PXIeRingDoubleOne && !paired && !circular && !stepTag && !stepSelector &&
            attempted==closed && closed<(clockSelector ? PXIeClockRounds(clockSelector):unsigned(PXIeRingRounds)) &&
            baseline(turns,closed,previous,fullTurn) && accepts(source);
    }
    static constexpr bool fullDuoStop(unsigned position) {
        return possible(1,position) && position>=PXIeRingFourCount*PXIeStreamBlockBytes+
               PXIeStreamOverlap+PXIeStreamGuard+64;
    }
    bool duoReady() const {
        return PXIeStampAPI>=PXIeDuoRepeatAPI && paired && duoSeries && duoRegistry &&
               !circular && !flowSelector && !stepTag && !stepSelector && !heldTag &&
               !launchTag && !frontClock && !clockSelector && source==PXIeRingAfterFront &&
               closed==attempted && closed && closed<PXIeDuoRepeatLimit && fullDuoStop(previous);
    }
    bool canMap() const {return ready() || duoReady() || rollingReady();}
    bool begin(Producer &p,uint64_t registry,unsigned selector,uint64_t request,unsigned from=0,bool conditioned=false,
               uint32_t tag=0,uint32_t role=0,uint64_t frontKey=0) {
        if (rollingStop) return false;
        // Continuations are independent 20 s starts on exactly the same
        // high-impedance front ends. The high word vetoes stale attempts.
        // Hardware uses only the private journal, never a user cursor.
        const bool series=selector==PXIeRingDuoTwenty && from==PXIeRingAfterFront &&
                          conditioned && frontKey==1000 && !tag && !role;
        if (paired && (!duoReady() || !series || registry!=duoRegistry ||
                       uint32_t(request>>32)!=previous)) return false;
        const unsigned priorStop=paired ? previous:0;
        const auto timing=PXIeClockRounds(selector);
        const unsigned key=PXIeDuoGateRequest(role);
        const auto stamp=PXIeDuoProfileBits(selector);
        const auto stimulus=(key || stamp || paired)?0u:uint32_t(request>>32);
        if (PXIeDuoGateMethod(selector) &&
            (!key || !conditioned || !PXIeDuoGateMatches(selector,role) ||
             !PXIeDuoGatePositions(role,tag,PXIeStampAPI) || closed)) return false;
        // A fast series uses only fixed, centered 1 Vpp front-end settings.
        // A new rate is accepted only after the preceding close handshake.
        const bool bulk=PXIeBulkMethod(selector);
        if ((closed && bulk!=bool(PXIeBulkMethod(frontClock))) || (fullTurn && !PXIeTurnMethod(selector)) ||
            (bulk && (PXIeStampAPI<PXIeBulkAPI || !conditioned || frontKey!=1000 || tag || role || stimulus)) ||
            (selector==PXIeRingDoubleOne && (!conditioned || tag || role || stimulus || closed || previous ||
             PXIeStampAPI<PXIeDoubleAPI)) ||
            !PXIeRingGateMatches(selector,stimulus) || (stimulus && (!conditioned || closed || tag || role)) ||
            (closed && PXIeClockRounds(clockSelector)!=timing) ||
            (timing && (!conditioned || !PXIeClockRequest(selector,closed+1,(uint64_t(tag)<<16)|pxieTomicLivePreset(10000,20)))) ||
            conditioned!=(from==PXIeRingAfterFront) || !canMap() || !accepts(from) ||
            ((PXIeDuoSelector(selector) || PXIeFlowSelector(selector)) && ((closed && !paired) || (from && !conditioned))) ||
            (tag && (!conditioned || (PXIeDuoSelector(selector) && !pxieTomicDuoTagValid(tag,PXIeStampAPI)) ||
                     !pxieTomicStreamTagValid(tag,PXIeStampAPI))) ||
            request!=(sequence(from,closed+1)|(uint64_t(tag)<<16)|(uint64_t((key?key:stimulus)|stamp|priorStop)<<32)) ||
            launchTag || !p.begin(registry,selector,role,stimulus)) return false;
        stepTag=stimulus;
        stepSelector=stimulus ? selector:0;
        launchTag=role;
        p.heldTag=heldTag=tag;
        p.priorTurn=fullTurn;
        clockSelector=timing ? selector:0;
        frontClock=conditioned && PXIeFrontClockMethod(selector) ? selector:0;
        if (paired) {
            p.duoPrior=closed;
            p.duoStop=previous;
        }
        duoSeries=series;
        duoRegistry=series ? registry:0;
        paired=p.duo;
        circular=PXIeFlowSelector(selector);
        flowSelector=p.flowSelector;
        source=from;
        ++attempted;
        return true;
    }
    bool receipt(const Producer &p,uint64_t registry,uint64_t round) const {
        const auto *h=p.header;
        const bool quiet=p.waitExpired();
        const unsigned priorStop=paired && closed ? previous:0;
        if (paired && (p.duoPrior!=closed || p.duoStop!=priorStop ||
            (duoSeries && (p.pairedSelector!=PXIeRingDuoTwenty || registry!=duoRegistry || heldTag ||
             source!=PXIeRingAfterFront || launchTag || attempted>PXIeDuoRepeatLimit)) ||
            (closed && (!duoSeries || !fullDuoStop(priorStop))))) return false;
        if (attempted!=closed+1 || p.stepTag!=stepTag || p.stepSelector!=stepSelector || p.launchTag!=launchTag || p.heldTag!=heldTag || paired!=p.duo || !p.completeDuo() || source>PXIeRingAfterFront ||
            round!=(sequence(source,attempted)|(uint64_t(heldTag)<<16)|(uint64_t((stepTag?stepTag:PXIeDuoGateRequest(launchTag))|PXIeDuoProfileBits(p.pairedSelector)|priorStop)<<32)) ||
            p.priorTurn!=fullTurn || !baseline(PXIeTurnMethod(frontClock),closed,previous,fullTurn) ||
            !registry || !h || (quiet ? PXIeRingState(h)!=PXIeRingNoStart:!p.next || PXIeRingState(h)!=PXIeRingDone) ||
            h->api!=PXIeStampAPI || h->registry!=registry || !p.control ||
            p.next>h->limit || p.next!=PXIeRingCount(h) || p.next!=PXIeRingCopied(p.control) ||
            (!quiet && p.next<h->limit && (!p.stopping || PXIeRingStopping(p.control)!=1))) return false;
        if (p.startMode()) {
            const auto stamp=PXIeDuoProfileBits(p.pairedSelector);
            if (p.gateMode() && !PXIeDuoGatePositions(launchTag,heldTag,PXIeStampAPI)) return false;
            for (unsigned i=0;i<2;++i) {
                const auto evidence=PXIeDuoStartWords(h,i)[29];
                if ((evidence&0xff000000u)!=stamp || (evidence>>48)!=(p.gateMode()?heldTag:0u)) return false;
            }
        }
        const auto *v=h->summary;
        const unsigned end=uint32_t(v[2]);
        if (stepTag && ((!quiet && !p.stepReady()) || source!=PXIeRingAfterFront || previous || closed ||
            v[3]!=(1ull<<32|h->divisor) || h->trace[7]!=(uint64_t(PXIeStreamBlockBytes)<<32|h->divisor) ||
            uint32_t(h->control[12]>>32)!=h->divisor ||
            v[5]!=(uint64_t(PXIeRingDeadlineUS/1000u*PXIeRingPeriodNS(stepSelector))<<32|PXIeRingStride) ||
            v[11]!=(uint64_t(!quiet && p.next<h->limit)<<32|h->limit) ||
            h->trace[11]!=p.stepProof[0] || h->trace[12]!=p.stepProof[1] ||
            h->trace[13]!=p.stepProof[2])) return false;
        if (quiet) {
            const uint64_t budget=circular ? PXIeFlowDeadline(h->limit,h->divisor):PXIeRingDeadlineUS/1000u*5000u;
            if (paired!=p.gateMode() || circular!=bool(PXIeFlowCount(h->limit)) || flowSelector!=p.flowSelector ||
                (circular && (!paired || !p.flowMatches())) || (!paired && heldTag) || clockSelector || attempted!=1 ||
                (paired && (source!=PXIeRingAfterFront || previous || h->divisor!=6250 ||
                v[3]!=(1ull<<32|6250) || v[5]!=(budget<<32|PXIeRingStride) ||
                v[11]!=h->limit || h->trace[7]!=(uint64_t(PXIeStreamBlockBytes)<<32|6250))) ||
                v[1]!=(1ull<<32) || v[4]!=(uint64_t(PXIeStreamOverlap)<<32|PXIeStreamBlockBytes) ||
                v[10]!=(sequence(source,0)|(uint64_t(heldTag)<<16)) || h->control[0]!=(10ull<<32) ||
                h->control[1]!=(1ull<<32|0x7c7fu)) return false;
            const unsigned zero[]={0,2,6,7,8,9,12,13,14,15};
            for (unsigned i:zero) if (v[i]) return false;
            return true;
        }
        if (clockSelector!=PXIeClockSelectorForLimit(h->limit)) return false;
        const bool wide=frontClock==PXIeRingDoubleOne;
        const bool bulk=PXIeBulkMethod(frontClock);
        const int large=PXIeLargeMethod(frontClock);
        const unsigned block=PXIeSweepBlock(large);
        if (p.largeMapping!=large) return false;
        if (wide!=(h->limit==PXIeDoubleCount) || bulk!=bool(PXIeBulkForLimit(h->limit))) return false;
        if (bulk) {
            PXIeRingLiveClock witness{};
            if (p.liveClockMethod!=frontClock || heldTag || !PXIeReadLiveClock(h,registry,frontClock,&witness) ||
                witness.round!=attempted || v[4]!=(uint64_t(PXIeStreamOverlap)<<32|block) ||
                h->trace[7]!=(uint64_t(block)<<32|h->divisor) ||
                !p.highWater || p.highWater>PXIeBulkSlots) return false;
        }
        if (wide) {
            PXIeRingLiveClock witness{};
            if (attempted!=1 || previous || p.liveClockMethod!=frontClock || heldTag ||
                !PXIeReadLiveClock(h,registry,frontClock,&witness) ||
                v[4]!=(uint64_t(PXIeStreamOverlap)<<32|PXIeDoubleBlockBytes) ||
                h->trace[7]!=(uint64_t(PXIeDoubleBlockBytes)<<32|500) ||
                !p.highWater || p.highWater>PXIeDoubleSlots) return false;
        }
        if (bool(frontClock)!=(source==PXIeRingAfterFront && !stepTag && !paired &&
            !circular && PXIeFrontClockShape(h->divisor,h->limit))) return false;
        if (clockSelector || frontClock) {
            const auto method=frontClock ? frontClock:clockSelector;
            const unsigned d=PXIeRingDivisor(method);
            if (h->limit!=PXIeRingLimit(method) || h->divisor!=d || v[3]!=(1ull<<32|d) ||
                v[11]!=(uint64_t(p.next<h->limit)<<32|h->limit) || source!=PXIeRingAfterFront ||
                (clockSelector && !PXIeClockRequest(clockSelector,attempted,(uint64_t(heldTag)<<16)|pxieTomicLivePreset(10000,20))) ||
                paired || circular || stepTag || (h->control[12]>>32)!=(0x02000000u|d) ||
                h->trace[11]!=(uint64_t(0x02000000u|d)<<32|31u) ||
                h->trace[12]!=0x6801e848e801e848ull ||
                h->trace[13]!=(uint64_t(0x0a000000u|d)<<32|(0x32000000u|d))) return false;
        }
        if (circular!=PXIeFlowCount(h->limit) || flowSelector!=p.flowSelector) return false;
        if (PXIeTurnMethod(frontClock)) {
            return !paired && !circular && !flowSelector && PXIeSweepComplete(p.next,large) &&
                !(end&63) && PXIeTurnWithin(p.next-1,end,h->limit) &&
                v[0]==(uint64_t(p.next)<<32|p.next) && v[1]==(1ull<<32|PXIeSweepMatches(p.next,large)) &&
                v[2]==(uint64_t(end)<<32|end) && v[5]==(uint64_t(PXIeTurnDeadline(h->limit))<<32|PXIeRingStride) &&
                v[10]==(uint64_t(previous)<<32|sequence(source,closed));
        }
        if (circular) {
            return attempted==1 && paired==bool(PXIeDuoSelector(flowSelector)) && p.flowMatches() && !previous &&
                PXIeFlowComplete(p.next) && !(end&63) && PXIeFlowWithin(p.next-1,end,h->limit) &&
                v[0]==(uint64_t(p.next)<<32|p.next) && v[1]==(1ull<<32|PXIeFlowMatches(p.next)) &&
                v[2]==(uint64_t(end)<<32|end) && v[5]==(uint64_t(PXIeFlowDeadline(h->limit,h->divisor))<<32|PXIeRingStride) &&
                v[10]==(uint64_t(heldTag)<<16|sequence(source,0)) &&
                v[3]==(1ull<<32|h->divisor) && v[11]==(uint64_t(p.next<h->limit)<<32|h->limit);
        }
        return v[0]==(uint64_t(p.next)<<32|p.next) && v[1]==(1ull<<32|(p.next-1)) &&
            v[2]==(uint64_t(end)<<32|end) && end>=p.next*(bulk ? PXIeBulkBlockBytes:wide ? PXIeDoubleBlockBytes:PXIeStreamBlockBytes)+PXIeStreamOverlap+PXIeStreamGuard+64 &&
            possible(attempted,end) && v[10]==(uint64_t(previous)<<32|uint64_t(heldTag)<<16|sequence(source,closed));
    }
    void finish(const Producer &p) {
        if (duoSeries && (p.next!=PXIeRingFourCount || p.stopping ||
                          PXIeRingStopping(p.control) || !p.pairMatches())) duoSeries=false;
        fullTurn=PXIeTurnMethod(frontClock) && p.next==p.header->limit ? frontClock:0;
        previous=uint32_t(p.header->summary[2]);
        closed=attempted;
    }
};
} // namespace topaz::stream
#endif
