#pragma once
#include "TomicSetup.h"

// Fixed positions during a local pair or single stream. The low preset
// refers to the previously checked high-Z path. No caller can specify
// a relay word, a raw DAC value, a physical voltage or a time delay.
enum { PXIeTerminationAPI=0x51600087 };
static inline int pxieTomicManualPosition(uint64_t key,uint64_t api,PXIeTomicPosition *out) {
    if (!out || key>>28 || !pxieTomicPosition(key&0x3ffffffu,api,out)) return 0;
    const uint32_t mask=(uint32_t)(key>>26);
    if (!mask) return 1;
    PXIeTomicPreset cfg;
    if (api<PXIeTerminationAPI || !pxieTomicPreset(out->preset,api,&cfg) || cfg.rangeMV>5000 ||
        (cfg.rangeMV==5000 && (((mask&1) && out->first) || ((mask&2) && out->second)))) return 0;
    out->loadMask=mask;
    return 1;
}

static inline uint32_t pxieTomicManualKey(uint32_t preset,int32_t first,int32_t second,
                                        uint32_t ac,uint32_t term) {
    if (term>3) return 0;
    const uint32_t base=pxieTomicCoupledKey(preset,first,second,ac);
    PXIeTomicPosition p;
    const uint32_t key=base|(term<<26);
    return base && pxieTomicManualPosition(key,PXIeStampAPI,&p) ? key:0;
}

// Large windows are only for local, zero-offset, 1 Vpp DC records in
// full bandwidth. Termination bits remain per input.
static inline int pxieTomicBufferLayout(uint64_t api,uint64_t records,uint64_t key) {
    return api>=PXIeBufferAPI && api<=PXIeStampAPI &&
           (records==2 || (api>=PXIeSegmentBufferAPI && (records==4 || records==8 || records==16))) &&
           (key&~(3ull<<26))==pxieTomicLivePreset(1000,300);
}

static inline uint32_t pxieTomicChannelLatch(uint32_t mv,uint32_t ac,uint32_t term,uint32_t i) {
    const uint32_t bit=1u<<i;
    return ((ac&bit ? 0u:2u) | (uint32_t)((term&bit) && mv>=2000))<<(2*i);
}

// Both members of a qualified sweep remain inseparable in the low word.
// Test the load against its own span, including the 5 V center-only rule.
enum { PXIeSplitRingAPI=0x51600091 };
static inline int pxieTomicPairMember(uint64_t preset,uint64_t api,uint32_t i,PXIeTomicPreset *out) {
    return pxieTomicPreset(pxieTomicSweepMember(preset,api,i),api,out);
}
static inline int pxieTomicRingPosition(uint64_t key,uint64_t api,PXIeTomicPosition *out) {
    if (!out || key>>28 || !pxieTomicStreamTagValid(key>>16,api)) return 0;
    const uint32_t preset=(uint32_t)key&0xffffu;
    if (preset<PXIeDualPresetBase) return pxieTomicManualPosition(key,api,out);
    if (api<PXIeSplitRingAPI) return 0;
    const uint32_t first=pxieTomicSweepMember(preset,api,0);
    PXIeTomicPosition p;
    if (!first || !pxieTomicPosition((key&0x3ff0000u)|first,api,&p)) return 0;
    p.preset=preset;
    p.loadMask=(uint32_t)(key>>26);
    for (uint32_t i=0;i<2;++i) {
        PXIeTomicPreset cfg;
        if (!pxieTomicPairMember(preset,api,i,&cfg)) return 0;
        if ((p.loadMask>>i)&1u) {
            if (cfg.rangeMV>5000 || (cfg.rangeMV==5000 && (i ? p.second:p.first))) return 0;
        }
    }
    *out=p;
    return 1;
}
static inline uint32_t pxieTomicRingKey(uint32_t preset,int32_t first,int32_t second,
                                       uint32_t ac,uint32_t term) {
    if (term>3) return 0;
    const uint32_t member=pxieTomicSweepMember(preset,PXIeStampAPI,0);
    const uint32_t base=pxieTomicCoupledKey(member,first,second,ac);
    const uint32_t key=(base&0x3ff0000u)|preset|(term<<26);
    PXIeTomicPosition p;
    return base && pxieTomicRingPosition(key,PXIeStampAPI,&p) ? key:0;
}

// Only local references can consume this request. Keep the return-step
// diagnostic, listener settings and hardware trigger in their own domains.
enum { PXIeSplitLocalAPI=0x51600092 };
static inline int pxieTomicLocalPosition(uint64_t key,uint64_t api,PXIeTomicPosition *out) {
    if ((key&0xffffu)<PXIeDualPresetBase) return pxieTomicManualPosition(key,api,out);
    return api>=PXIeSplitLocalAPI && pxieTomicRingPosition(key,api,out);
}

// Only B in fixed-offset joint input mode may use the extended listener
// receipt. Its selector is a position plus the high-Z sweep's exact preset.
// Bit 31 tags a request, never a stored receipt. A centered high-Z DC
// receiver keeps the original wire value of zero.
enum { PXIeListenerPathAPI=0x5160008c, PXIeJointSweepAPI=0x51600094 };
static inline int pxieTomicListenerSetting(uint64_t key,uint64_t api,PXIeTomicPosition *out) {
    if (api<PXIeListenerPathAPI || api>PXIeStampAPI || !(key>>16) ||
        ((key&0xffffu)>=PXIeDualPresetBase && api<PXIeJointSweepAPI)) return 0;
    return pxieTomicLocalPosition(key,api,out);
}
static inline uint64_t pxieTomicListenerWord(uint64_t key,uint64_t api,uint32_t i) {
    PXIeTomicPosition p;
    PXIeTomicPreset cfg;
    // With unequal ranges, retain both relay words even at zero
    // offset, high impedance and DC. This does not add a request key.
    const int centered=key>=PXIeDualPresetBase && key<=0xffff && api>=PXIeJointSweepAPI;
    if (i>1 || !(centered ? pxieTomicLocalPosition(key,api,&p):pxieTomicListenerSetting(key,api,&p)) ||
        !pxieTomicPairMember(p.preset,api,i,&cfg)) return 0;
    const PXIeTomicInput request={((p.loadMask>>i)&1) ? 50u:1000000u,
        (p.acMask>>i)&1u,cfg.filterMHz,cfg.rangeMV,0};
    PXIeTomicRelay relay;
    return pxieTomicRelay(request,&relay) ? relay.word:0;
}

// Warm and cold phases use the same four logical latch states. A 50 Ω
// transition duplicates the relevant state on the two sides of the wait.
// Both duplicates are checked before the driver publishes this code.
static inline uint32_t pxieTomicHeldProof(uint32_t mv,uint32_t ac,uint32_t term) {
    if (ac>3 || term>3) return 0xffffffffu;
    if (!term) return pxieTomicLatchProof(ac);
    const uint32_t a=pxieTomicChannelLatch(mv,ac,term,0);
    const uint32_t b=pxieTomicChannelLatch(mv,ac,term,1);
    return 0x8000u|(term<<12)|a|((a|b)<<4)|(b<<8);
}

static inline uint32_t pxieTomicSweepProof(uint32_t preset,uint64_t api,uint32_t ac,uint32_t term) {
    PXIeTomicPreset a,b;
    if (ac>3 || term>3 || !pxieTomicPairMember(preset,api,0,&a) ||
        !pxieTomicPairMember(preset,api,1,&b)) return 0xffffffffu;
    if (!term) return pxieTomicLatchProof(ac);
    const uint32_t x=pxieTomicChannelLatch(a.rangeMV,ac,term,0);
    const uint32_t y=pxieTomicChannelLatch(b.rangeMV,ac,term,1);
    return 0x8000u|(term<<12)|x|((x|y)<<4)|(y<<8);
}

static inline uint32_t pxieTomicLoadCount(uint32_t term) {
    return (term&1u)+((term>>1)&1u);
}

// All 50 Ω ranges use the top capacitor row. The third bandwidth
// selection requests the unfiltered path, 500 MHz at 50 Ω.
static inline int pxieTomicTerminatedInput(const uint8_t *data,size_t n,uint32_t i,
        uint32_t mv,uint32_t filter,uint32_t ac,int32_t step,PXIeTomicPlan *out) {
    if (!data || !out || i>1 || ac>1 || mv>5000 || step< -4 || step>4 || (mv==5000 && step)) return 0;
    const uint32_t issues=pxieTomicHealth(data,n,i,50,ac,filter,mv,1);
    if (issues&(PXIeHealthSelection|PXIeHealthRange|PXIeHealthResidual|PXIeHealthFrontGuard|
                PXIeHealthCenter|PXIeHealthTrim|PXIeHealthCaps)) return 0;
    const double span=mv/1000.,delta=step*span/32.;
    const PXIeTomicPlan origin=pxieTomicFront(data,n,i,50,ac,filter,mv,0,1,0);
    const PXIeTomicPlan p=pxieTomicFront(data,n,i,50,ac,filter,mv,delta,1,0);
    if (origin.status!=PXIeTomicOK || p.status!=PXIeTomicOK || origin.adc!=2*i || p.adc!=2*i ||
        p.bandMHz!=(filter ? filter:500u) || p.actualRange!=origin.actualRange ||
        origin.offsetDAC<24576 || origin.offsetDAC>40960 ||
        !(origin.actualOffset>=-span*0.001 && origin.actualOffset<=span*0.001) ||
        !(p.actualOffset>=delta-span*0.001 && p.actualOffset<=delta+span*0.001) ||
        p.offsetDAC<8192 || p.offsetDAC>57344 ||
        (step>0 && p.offsetDAC>=origin.offsetDAC) || (step<0 && p.offsetDAC<=origin.offsetDAC)) return 0;
    *out=p;
    return 1;
}

// If either input is terminated, the complete path follows k3579.
// The final transition to the startup AC latch omits 600 us when the
// selected channel was already AC. Legacy high-Z holds keep their
// conservative release interval and receipt.
static inline uint32_t pxieTomicHeldWait(uint32_t mv,uint32_t ac,uint32_t term,
        uint32_t i,uint32_t dacUS,int release) {
    const int low=(term>>i)&1;
    const uint32_t base=low ? 2650u+dacUS:pxieTomicTransitionUS(mv,dacUS);
    return base-(release && term && ((ac>>i)&1u) ? 600u:0u);
}
