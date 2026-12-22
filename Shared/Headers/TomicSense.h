#pragma once
#include "TomicTermination.h"

// Fixed input presets for an analog receiver. These keys belong
// to the passive path only. They never describe step trials or DAC codes.
// Preserve all 32 original keys. Further levels sit strictly inside the
// same 10-25% envelope, on a half-percent grid. Reject duplicate encodings.
enum { PXIeSenseChoices=32, PXIeSenseGridCount=248, PXIeSenseGridAPI=0x51600077 };
static inline uint32_t pxieSenseGridKey(uint32_t index) {
    if (index>=PXIeSenseGridCount) return 0;
    if (index<PXIeSenseChoices) return index+1;
    const uint32_t row=(index-PXIeSenseChoices)/8;
    return 256u+8*(1+row+row/9)+(index&7u);
}
static inline int pxieSenseKeyValid(uint64_t key,uint64_t api) {
    if (api>PXIeStampAPI || api<0x5160006a) return 0;
    if (key && key<=PXIeSenseChoices) return 1;
    if (api<PXIeSenseGridAPI || key<264 || key>=496) return 0;
    return ((uint32_t)(key-256)/8)%10!=0;
}
typedef struct {
    uint32_t input, rising;
    int32_t levelUV;
} PXIeSenseChoice;

static inline int pxieSenseChoice(uint64_t key,uint32_t rangeMV,PXIeSenseChoice *out) {
    if (!out || !pxieTomicTrialRange(rangeMV) || !pxieSenseKeyValid(key,PXIeStampAPI)) return 0;
    const int extra=key>PXIeSenseChoices;
    const uint32_t slot=(uint32_t)key-(extra?256u:1u);
    const uint32_t steps=extra ? 20+slot/8 : 20+10*(slot/8);
    // Preserve whole millivolts on the host and on the wire. Reject a
    // fractional grid point rather than rounding it to another selector.
    if ((steps*rangeMV)%200) return 0;
    const int32_t mv=(int32_t)((steps*rangeMV)/200);
    out->input=slot&1;
    out->rising=(slot&2)==0;
    out->levelUV=((slot&4) ? -mv:mv)*1000;
    return 1;
}

// Natural two-edge receiver only. A quiet comparator check must keep its
// original same-side margin. Zero has one sign and four input/polarity
// combinations. Each subsequent row adds 0.5% of the span on either side.
enum { PXIeInputCenterAPI=0x51600083, PXIeInputCenterKey=512, PXIeInputGridCount=404 };
static inline uint32_t pxieInputGridKey(uint32_t index) {
    if (index<PXIeSenseGridCount) return pxieSenseGridKey(index);
    if (index>=PXIeInputGridCount) return 0;
    const uint32_t n=index-PXIeSenseGridCount;
    return PXIeInputCenterKey+n+(n>=4 ? 4:0);
}
// Only the two-edge receiver accepts a fixed vertical position in bits
// 16..23, independent of the absolute input-referred comparator level.
// Bits 24..25 select AC and bits 26..27 select 50 ohms, CH0 first.
// Bits 10..11 select a bounded hysteresis request. A 0xe tag in
// bits 12..15 enables 1/400-span setpoints that the older grid cannot
// represent. Tags 8 to 11 add two magnitude bits for 1/2000-span
// record triggers. No selector accepts comparator DAC codes.
enum { PXIeInputCouplingAPI=0x51600086, PXIeInputLoadAPI=0x51600089, PXIeInputPositionAPI=0x5160008b,
       PXIeInputHysteresisAPI=0x5160008e, PXIeInputLevelMask=1023,
       PXIeFineInputAPI=0x5160009a, PXIeFineInputTag=0xe000, PXIeInputTagMask=0xf000,
       PXIeRecordLevelAPI=0x516000db, PXIeRecordLevelTag=0x8000, PXIeRecordLevelMask=0xc000 };
static inline int pxieFineInput(uint64_t key) {
    return (key&PXIeInputTagMask)==PXIeFineInputTag;
}
// Keep one encoding per physical request, including a single zero.
static inline uint32_t pxieFineInputKey(uint32_t rangeMV,uint32_t magnitude,
                                        uint32_t input,uint32_t rising,uint32_t negative) {
    if (!pxieTomicTrialRange(rangeMV) || !magnitude || magnitude>100 ||
        input>1 || rising>1 || negative>1 ||
        (!(magnitude&1u) && !(magnitude*rangeMV%400u))) return 0;
    return PXIeFineInputTag | (magnitude<<3) | (negative<<2) | ((1u-rising)<<1) | input;
}
// Signed units of 0.25% of the selected source span. Preserve all
// historical integer requests byte for byte, including a single zero.
static inline uint32_t pxieInputSetpoint(uint32_t rangeMV,int32_t steps,
                                         uint32_t input,uint32_t rising,uint64_t api) {
    if (!pxieTomicTrialRange(rangeMV) || steps < -100 || steps>100 || input>1 || rising>1 ||
        api<0x5160006a || api>PXIeStampAPI) return 0;
    const uint32_t n=(uint32_t)(steps<0 ? -steps:steps);
    if ((n&1u) || ((rangeMV*n)%400u))
        return api>=PXIeFineInputAPI ? pxieFineInputKey(rangeMV,n,input,rising,steps<0):0;
    const uint32_t half=n/2;
    const uint32_t side=input | ((1u-rising)<<1) | ((steps<0 ? 1u:0u)<<2);
    if (half<20) return api>=PXIeInputCenterAPI ? PXIeInputCenterKey+half*8+side:0;
    if (!(half%10)) return 1+8*(half/10-2)+side;
    return api>=PXIeSenseGridAPI ? 256+8*(half-20)+side:0;
}
// Record magnitude bits 7 and 8 are stored in bits 12 and 13. Bits
// 10 and 11 continue to carry the hysteresis selector in every layout.
static inline int pxieRecordLevel(uint64_t key) {
    return (key&PXIeRecordLevelMask)==PXIeRecordLevelTag;
}
static inline uint32_t pxieRecordMagnitude(uint64_t key) {
    return ((uint32_t)(key>>3)&127u)|((uint32_t)(key>>5)&384u);
}
static inline uint32_t pxieRecordSetpoint(uint32_t rangeMV,int32_t steps,
                                          uint32_t input,uint32_t rising,uint64_t api) {
    if (!pxieTomicTrialRange(rangeMV) || steps < -500 || steps>500 || input>1 || rising>1) return 0;
    // The old wire representation is canonical, including zero and both ends.
    if (steps%5==0) return pxieInputSetpoint(rangeMV,steps/5,input,rising,api);
    if (api<PXIeRecordLevelAPI || api>PXIeStampAPI) return 0;
    const uint32_t n=(uint32_t)(steps<0 ? -steps:steps);
    return PXIeRecordLevelTag|((n&384u)<<5)|((n&127u)<<3)|
           ((steps<0 ? 1u:0u)<<2)|((1u-rising)<<1)|input;
}
static inline uint32_t pxieInputChannel(uint64_t key) {
    const uint32_t raw=(uint32_t)key&PXIeInputLevelMask;
    return (!pxieFineInput(key) && !pxieRecordLevel(key) && raw<=PXIeSenseChoices ? raw-1:raw)&1u;
}
static inline uint32_t pxieInputHysteresisPercent(uint64_t key) {
    switch ((key>>10)&3u) {
        case 1: return 1;
        case 2: return 5;
        case 3: return 10;
        default: return 0;
    }
}
static inline int pxieInputKeyValid(uint64_t key,uint64_t api) {
    if (key>>24) {
        if ((key>>28) || api<PXIeInputCouplingAPI || ((key>>26) && api<PXIeInputLoadAPI)) return 0;
        key&=0xffffffu;
    }
    if (key>>16) {
        if (api<PXIeInputPositionAPI || !pxieTomicPositionTagValid(key>>16,api)) return 0;
        key&=0xffffu;
    }
    if (pxieRecordLevel(key)) {
        const uint32_t n=pxieRecordMagnitude(key);
        return api>=PXIeRecordLevelAPI && api<=PXIeStampAPI && n<500u && (n%5u);
    }
    if (pxieFineInput(key)) {
        const uint32_t magnitude=((uint32_t)key&PXIeInputLevelMask)>>3;
        return api>=PXIeFineInputAPI && api<=PXIeStampAPI && magnitude && magnitude<=100 && (magnitude&7u);
    }
    if (key>>10) {
        if (api<PXIeInputHysteresisAPI || key>>12) return 0;
        key&=PXIeInputLevelMask;
    }
    if (key<PXIeInputCenterKey) return pxieSenseKeyValid(key,api);
    if (api<PXIeInputCenterAPI || api>PXIeStampAPI || key>=PXIeInputCenterKey+160) return 0;
    return key<PXIeInputCenterKey+4 || key>=PXIeInputCenterKey+8;
}
static inline int pxieInputLevel(uint64_t key,uint32_t rangeMV,PXIeSenseChoice *out) {
    if (!pxieInputKeyValid(key,PXIeStampAPI) || ((key>>26) && rangeMV>5000)) return 0;
    if (pxieRecordLevel(key)) {
        const uint32_t v=(uint32_t)key&(PXIeInputTagMask|PXIeInputLevelMask);
        const int32_t n=(int32_t)pxieRecordMagnitude(v);
        const int32_t steps=(v&4u) ? -n:n;
        const uint32_t input=v&1u,rising=(v&2u)==0;
        if (!out || pxieRecordSetpoint(rangeMV,steps,input,rising,PXIeStampAPI)!=v) return 0;
        // Each permitted range is even in mV. All values fit signed 32 bits.
        out->levelUV=steps*(int32_t)(rangeMV/2u);
        out->input=input;
        out->rising=rising;
        return 1;
    }
    if (pxieFineInput(key)) {
        const uint32_t v=(uint32_t)key&(PXIeInputTagMask|PXIeInputLevelMask);
        const uint32_t n=(v&PXIeInputLevelMask)>>3;
        const uint32_t input=v&1u,rising=(v&2u)==0,negative=(v>>2)&1u;
        if (!out || pxieFineInputKey(rangeMV,n,input,rising,negative)!=v) return 0;
        // All ten supported spans are multiples of 50 mV. The smallest
        // increment is 125 uV and the largest absolute value 12,500,000 uV.
        const int32_t uv=(int32_t)(rangeMV*n*5u/2u);
        out->levelUV=negative ? -uv:uv;
        out->input=input;
        out->rising=rising;
        return 1;
    }
    key&=PXIeInputLevelMask;
    if (key<PXIeInputCenterKey) return pxieSenseChoice(key,rangeMV,out);
    if (!out || !pxieTomicTrialRange(rangeMV)) return 0;
    const uint32_t slot=(uint32_t)key-PXIeInputCenterKey;
    const uint32_t scaled=(slot/8)*rangeMV;
    if (scaled%200) return 0;
    const int32_t mv=(int32_t)(scaled/200);
    out->input=slot&1;
    out->rising=(slot&2)==0;
    out->levelUV=((slot&4) ? -mv:mv)*1000;
    return 1;
}

// Keep the trigger in the middle half of both the unshifted and the
// selected window. Integer comparison avoids boundary rounding on 50 mV.
static inline int pxieInputLimits(uint64_t key,uint32_t rangeMV,const PXIeSenseChoice *out,
                                  const PXIeTomicPosition *pos) {
    if (!out || !pos || !pxieTomicTrialRange(rangeMV)) return 0;
    const int32_t step=out->input ? pos->second:pos->first;
    const int64_t span=(int64_t)rangeMV*1000;
    const int64_t relative=32ll*out->levelUV-step*span;
    if (relative < -8*span || relative>8*span) return 0;
    const int32_t percent=(int32_t)pxieInputHysteresisPercent(key);
    if (!percent) return 1;
    // Before the calibrated DAC margin, the default rearm can reach
    // 27.5% of the span. Retain that envelope for both vertical centers.
    // Use integer microvolts to retain 25 µV resolution on the 50 mV span.
    const int64_t change=(out->rising ? -8:8)*percent*span;
    const int64_t a=800ll*out->levelUV+change,b=25*relative+change;
    const int64_t limit=220*span;
    return a>=-limit && a<=limit && b>=-limit && b<=limit;
}
static inline int pxieInputSetting(uint64_t key,uint32_t rangeMV,PXIeSenseChoice *out,
                                   PXIeTomicPosition *pos) {
    const uint32_t preset=pxieTomicLivePreset(rangeMV,20);
    return pxieInputLevel(key,rangeMV,out) && preset &&
        pxieTomicManualPosition((key&0xfff0000u)|preset,PXIeStampAPI,pos) &&
        pxieInputLimits(key,rangeMV,out,pos);
}

enum { PXIeSplitInputAPI=0x51600093 };
// The low 32 selectors are one-based. Every extended row starts
// at an even key. Decode the source before testing its mV grid.
static inline int pxieInputFromSweep(uint64_t key,uint64_t preset,uint64_t api,
            PXIeSenseChoice *out,PXIeTomicPosition *pos,PXIeTomicPreset *cfg) {
    if (!out || !pos || !cfg || !pxieInputKeyValid(key,api) || preset>0xffff ||
        (preset>=PXIeDualPresetBase && api<PXIeSplitInputAPI)) return 0;
    const uint32_t raw=(uint32_t)key&(PXIeInputLevelMask|PXIeInputTagMask);
    const uint32_t channel=pxieInputChannel(raw);
    // Only the per-input decoder checks the 50 Ω constraints of both
    // inputs. Applying the source's limit to its peer can reject valid
    // captures or admit an out-of-range terminated input.
    return pxieTomicPairMember(preset,api,channel,cfg) &&
        pxieTomicLocalPosition((key&0xfff0000u)|preset,api,pos) &&
        pxieInputLevel(raw,cfg->rangeMV,out) && out->input==channel &&
        pxieInputLimits(key,cfg->rangeMV,out,pos);
}

static inline int pxieInputChoice(uint64_t key,uint32_t rangeMV,PXIeSenseChoice *out) {
    PXIeTomicPosition p;
    return pxieInputSetting(key,rangeMV,out,&p);
}

// Select NI's default or one of three explicit widths. Only the rearm
// comparator moves. Its additional margin follows the calibrated range.
// The quiet diagnostic and the step stimulus cannot select these widths.
static inline int pxieInputPlanForPreset(const uint8_t *data,size_t length,uint64_t key,
                                         uint64_t preset,PXIeTomicPlan *out) {
    PXIeTomicPreset cfg;
    PXIeSenseChoice c;
    PXIeTomicPosition pos;
    if (!data || !out || !pxieInputFromSweep(key,preset,PXIeStampAPI,&c,&pos,&cfg)) return 0;
    const uint32_t rangeMV=cfg.rangeMV;
    const double level=c.levelUV/1000000.,scale=rangeMV/1000.;
    const int32_t boundary=(int32_t)rangeMV*100;
    const int outside=c.levelUV>=boundary || c.levelUV<=-boundary;
    // At 1 MΩ, NI maps AC to the same numeric SelfCal2 rows for
    // center, span and intercept. Only the relay latches differ.
    const uint32_t term=pos.loadMask,ac=pos.acMask;
    const int32_t step=c.input ? pos.second:pos.first;
    const double offset=step*scale/32.;
    const uint32_t low=(term>>c.input)&1u,coupling=low ? ((ac>>c.input)&1u):0u;
    const uint32_t percent=pxieInputHysteresisPercent(key);
    const double request=scale*percent/100.;
    const PXIeTomicPlan p=pxieTomicResolveWidth(data,length,c.input,low ? 50:1000000,coupling,
                        cfg.filterMHz,rangeMV,offset,c.rising,level,request);
    const double active=c.rising ? p.highV:p.lowV;
    const double rearm=c.rising ? p.lowV:p.highV;
    const double width=(percent ? request:0.025*scale)+0.0275*p.actualRange;
    const double target=c.rising ? level-width:level+width;
    if (percent) {
        const double tolerance=(low ? 0.000751:0.0007)*scale;
        const double bound=(low ? 0.318:0.311)*scale;
        if (!(p.lowV<p.highV && p.lowV>=offset-bound && p.highV<=offset+bound &&
              p.lowV>=-bound && p.highV<=bound) ||
            !(rearm>=target-tolerance && rearm<=target+tolerance)) return 0;
    }
    if (low) {
        // The DAC margin scales with the actual range in the termination
        // table. Check both quantization errors against the nominal width.
        PXIeTomicPlan held;
        if (!pxieTomicTerminatedInput(data,length,c.input,rangeMV,cfg.filterMHz,coupling,step,&held) ||
            p.status!=PXIeTomicOK || p.adc!=2*c.input || p.bandMHz!=held.bandMHz ||
            p.offsetDAC!=held.offsetDAC || p.actualRange!=held.actualRange || p.actualOffset!=held.actualOffset ||
            p.lowDAC<1024 || p.lowDAC>3072 || p.highDAC<1024 || p.highDAC>3072) return 0;
        const double tolerance=0.000751*scale;
        if (!(active>=level-tolerance && active<=level+tolerance) ||
            !(rearm>=target-tolerance && rearm<=target+tolerance) ||
            (!percent && (!(p.lowV<p.highV && p.lowV>=offset-0.318*scale && p.highV<=offset+0.318*scale) ||
             (outside && !(c.levelUV>0 ? p.lowV>0:p.highV<0))))) return 0;
        *out=p;
        return 1;
    }
    if (p.status!=PXIeTomicOK || p.adc!=2*c.input || p.bandMHz!=cfg.bandMHz ||
        !(p.actualRange>=0.75*scale && p.actualRange<=1.25*scale) ||
        !(p.actualOffset>=offset-0.001*scale && p.actualOffset<=offset+0.001*scale) ||
        p.offsetDAC<(step ? 8192u:24576u) || p.offsetDAC>(step ? 57344u:40960u) || p.lowDAC<1024 || p.lowDAC>3072 ||
        p.highDAC<1024 || p.highDAC>3072 ||
        !(active>=level-0.0007*scale && active<=level+0.0007*scale)) return 0;
    if (!percent && (!(p.lowV>=offset-0.311*scale && p.highV<=offset+0.311*scale) ||
        (outside ? !(c.levelUV>0 ? p.lowV>=0.038*scale : p.highV<=-0.038*scale)
                                : !(p.lowV>=-0.157*scale && p.highV<=0.157*scale)) ||
        !(p.highV-p.lowV>=0.044*scale && p.highV-p.lowV<=0.061*scale))) return 0;
    if (step) {
        const PXIeTomicPlan origin=pxieTomicFront(data,length,c.input,1000000,0,cfg.filterMHz,rangeMV,0,1,0);
        if (origin.status!=PXIeTomicOK || origin.offsetDAC<24576 || origin.offsetDAC>40960 ||
            !(origin.actualOffset>=-0.001*scale && origin.actualOffset<=0.001*scale) ||
            (step>0 ? p.offsetDAC>=origin.offsetDAC:p.offsetDAC<=origin.offsetDAC) ||
            !(rearm>=target-0.0007*scale && rearm<=target+0.0007*scale)) return 0;
    }
    *out=p;
    return 1;
}
static inline int pxieSensePlanForPreset(const uint8_t *data,size_t length,uint64_t key,
                                         uint64_t preset,PXIeTomicPlan *out) {
    return pxieSenseKeyValid(key,PXIeStampAPI) &&
           pxieInputPlanForPreset(data,length,key,preset,out);
}
static inline int pxieSensePlan(const uint8_t *data,size_t length,uint64_t key,
                                uint32_t rangeMV,PXIeTomicPlan *out) {
    return pxieTomicTrialRange(rangeMV) && pxieSensePlanForPreset(data,length,key,pxieTomicLivePreset(rangeMV,20),out);
}
