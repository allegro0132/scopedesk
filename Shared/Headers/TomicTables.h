#pragma once
#include <stdint.h>
#include <stddef.h>
#include "TopazAPI.h"

// Pure calculations shared by DriverKit and the Swift preview. No client
// pointer or result of a preview is ever used as a serial command. The
// caller must verify the six EEPROM areas before passing the numeric image.
// All positions are relative to the 28 KiB logical calibration image.
enum {
    PXIeTomicInvalid = 0, PXIeTomicOK, PXIeTomicUnsupported,
    PXIeTomicFrontData, PXIeTomicOffsetLimit, PXIeTomicLevelLimit,
    PXIeTomicTriggerData
};

typedef struct {
    uint32_t slope, mid, range, zero;
    uint32_t lowMid, lowSlope, highMid, highSlope;
} PXIeTomicKeys;

typedef struct {
    PXIeTomicKeys keys;
    uint32_t status, bandMHz, adc, offsetDAC, lowDAC, highDAC;
    double actualRange, actualOffset, offsetSlope, lowV, highV;
} PXIeTomicPlan;

static inline uint32_t pxieTomicU32(const uint8_t *data, uint32_t index) {
    return (uint32_t)data[index] | (uint32_t)data[index+1] << 8 |
           (uint32_t)data[index+2] << 16 | (uint32_t)data[index+3] << 24;
}

// Analog FEM routes can timestamp the comparator before the synchronized
// reference. The two v90 records both lead by exactly 19 coarse ticks.
// Keep this exception local to the analog path. Only phase and fine code
// affect the sample position, just as in the original k1213 routine.
static inline int pxieTriggeredReferenceOK(uint64_t word, uint64_t reference, uint32_t divisor) {
    const uint64_t coarse = word >> 12;
    if (!word || !reference || (!pxieTriggerDivider(divisor) && divisor != 1250)) return 0;
    if (coarse < reference) return reference - coarse == 19;
    return coarse - reference < 128u * divisor;
}
static inline int pxieTomicReferenceOK(uint64_t word, uint64_t reference, uint32_t divisor) {
    return (divisor==1 || divisor==1250) && pxieTriggeredReferenceOK(word,reference,divisor);
}

// The time detector's transfer interval is in SelfCal2. Field 35 is
// the maximum, field 36 the minimum. Reject erased or reversed ranges.
typedef struct { uint32_t minCode, maxCode; } PXIeTomicTDC;

static inline int pxieTomicTDC(const uint8_t *data, size_t length, PXIeTomicTDC *out) {
    if (!data || length != 0x7000 || !out) return 0;
    const PXIeTomicTDC t = {pxieTomicU32(data,8044),pxieTomicU32(data,8040)};
    if (t.minCode >= t.maxCode || t.maxCode > 255) return 0;
    *out = t;
    return 1;
}

static inline double pxieTomicF32(const uint8_t *data, uint32_t index) {
    uint32_t bits = pxieTomicU32(data,index);
    float value;
    __builtin_memcpy(&value,&bits,sizeof(value));
    return value;
}

// Read-only field 1 preview for the nominal two-input clock, the ordinary
// analog source and Topaz's zero pipeline adjustment. These two quantized
// counts are independent. Neither is added to a DMA address or a timestamp.
typedef struct {
    double seconds;
    int32_t clocks, samples;
} PXIeTomicTiming;

static inline int pxieTomicTiming(const uint8_t *data, size_t length, uint32_t input,
        uint32_t rising, uint32_t divisor, PXIeTomicTiming *out) {
    if (!data || !out || length != 0x7000 || input>1 || rising>1) return 0;
    switch (divisor) {
        case 1: case 500: case 1250: case 2500: case 5000: case 6250: case 12500: break;
        default: return 0;
    }
    const double s = pxieTomicF32(data,8048+4*(input*2+rising));
    const double magnitude = s<0 ? -s : s;
    const double rate = 2500000000.;
    // Bound both conversions before casting, including NaN and infinity.
    // This is an arithmetic guard, not a factory tolerance.
    if (!(magnitude*rate <= 2147483647.)) return 0;
    const double rawClocks = magnitude*(rate/8);
    const int32_t whole = (int32_t)rawClocks;
    const int32_t clocks = whole+(rawClocks>whole);
    const int32_t samples = (int32_t)(magnitude/(divisor/rate)+0.5);
    const PXIeTomicTiming result = {s, s<0 ? -clocks:clocks, s<0 ? -samples:samples};
    *out = result;
    return 1;
}

// Modes 0 and 8..11 have separate entries. This function is deliberately
// restricted to the two-input product, mode 4, probe attenuation 1.
static inline uint32_t pxieTomicKeys(uint32_t input, uint32_t ohm, uint32_t ac,
                                     uint32_t filterMHz, uint32_t rangeMV,
                                     uint32_t rising, PXIeTomicKeys *result) {
    if (!result || input > 1 || ac > 1 || rising > 1 || (ohm != 50 && ohm != 1000000))
        return PXIeTomicInvalid;
    // Physical row only. Map 1 MΩ AC requests to their verified DC aliases in the caller.
    if (ac && ohm != 50) return PXIeTomicUnsupported;
    uint32_t band;
    switch (filterMHz) {
        case 20: band = 0; break;
        case 175: band = 1; break;
        case 0: band = 2; break;
        default: return PXIeTomicInvalid;
    }
    uint32_t index;
    switch (rangeMV) {
        case 50: index = 0; break;
        case 100: index = 1; break;
        case 200: index = 2; break;
        case 500: index = 3; break;
        // The 631 mV calibration step is never user selectable.
        case 1000: index = 5; break;
        case 2000: index = 6; break;
        case 5000: index = 7; break;
        case 10000: index = 8; break;
        case 20000: index = 9; break;
        case 50000: index = 10; break;
        default: return PXIeTomicInvalid;
    }
    if (ohm == 50 && index >= 8) return PXIeTomicInvalid;
    PXIeTomicKeys k;
    const uint32_t path = (8 + input) * 3 + band;
    k.slope = 388 + 4 * (2 * input * 19 + (ohm == 50 ? 0 : 8) + index);
    if (ohm == 50) {
        const uint32_t pos = 4 * ((2 * path + ac) * 8 + index);
        k.mid = 8256 + pos;
        k.range = 10176 + pos;
        k.zero = 12096 + pos;
    } else {
        const uint32_t pos = 4 * (path * 11 + index);
        k.mid = 14016 + pos;
        k.range = 15336 + pos;
        k.zero = 16656 + pos;
    }
    const uint32_t key = 4 * (input * 2 + rising);
    k.lowMid = 8128 + key;
    k.lowSlope = 8192 + key;
    k.highMid = k.lowMid + 32;
    k.highSlope = k.lowSlope + 32;
    *result = k;
    return PXIeTomicOK;
}

// Four converter cores in mode 4. Logical input 0 owns cores 0/1,
// input 1 owns 2/3. These indices say nothing about DMA column order.
// Invalid high bits must never be truncated to a plausible trim.
typedef struct { uint32_t offset, gain, phase; } PXIeTomicTrim;
// Each of the three fields holds six rows of four cores. The rows are in
// the order of modes 8, 9, 10, 11, 4 and 0. Modes 8 and 10 put all four
// cores on converter input A (logical input 0) or C (logical input 1).
// Rows 9 and 11 are blank on a two-input board and never selectable.
static inline uint32_t pxieTomicTrimRow(uint32_t mode) {
    return mode==8 ? 17984u : mode==10 ? 18016u : mode==4 ? 18048u : 0u;
}
static inline int pxieTomicTrimFor(const uint8_t *data, size_t length, uint32_t mode, uint32_t adc,
                                    PXIeTomicTrim *out) {
    const uint32_t row = pxieTomicTrimRow(mode);
    if (!data || !out || length != 0x7000 || adc > 3 || !row) return 0;
    PXIeTomicTrim word;
    word.offset = pxieTomicU32(data,row+4*adc);
    word.gain = pxieTomicU32(data,row+96+4*adc);
    word.phase = pxieTomicU32(data,row+192+4*adc);
    if ((word.offset | word.gain | word.phase) > 1023) return 0;
    *out = word;
    return 1;
}
static inline int pxieTomicTrim(const uint8_t *data, size_t length, uint32_t adc,
                                 PXIeTomicTrim *out) {
    return pxieTomicTrimFor(data,length,4,adc,out);
}
// A card that was never adjusted for one-channel sampling keeps 512 in
// all twelve cells. The reference core is fixed at 512 in gain and phase
// by the factory procedure. Anything else is not this kind of row.
static inline int pxieTomicOneCalibrated(const uint8_t *data, size_t length, uint32_t mode) {
    if (mode != 8 && mode != 10) return 0;
    const uint32_t reference = mode==8 ? 0u : 2u;
    uint32_t adjusted = 0;
    for (uint32_t adc=0; adc<4; ++adc) {
        PXIeTomicTrim v;
        if (!pxieTomicTrimFor(data,length,mode,adc,&v)) return 0;
        if (adc==reference ? (v.gain!=512 || v.phase!=512) : (!v.gain || !v.phase)) return 0;
        adjusted |= (v.offset^512u) | (v.gain^512u) | (v.phase^512u);
    }
    return adjusted != 0;
}

// The one-channel cells sit four paths ahead of the two-input cells of the
// same input, band and range. 50 Ω has two coupling rows of eight ranges, 1 MΩ has eleven. The
// DAC word stays the one the two-input plan selected. This row says which
// input voltage it centres, and the span of all four cores together.
// Logical CH1 + ADC mode 10 resolves to path 5, not path 6 (raw ADC 2).
// The voltage keys use logical channel 1. The converter trims above really
// do use mode 10. See tools/trace_quad_reference.py for both resolutions.
// NI populates it on two-input boards but documents no 5160 limits for it.
static inline int pxieTomicOneScaleForLoad(const uint8_t *data, size_t length, uint32_t input,
                                    uint32_t filterMHz, uint32_t rangeMV, uint32_t dac, uint32_t ohms,
                                    double *range, double *zero) {
    PXIeTomicKeys k;
    if (!data || length != 0x7000 || !range || !zero || dac > 65535 ||
        !pxieTomicOneCalibrated(data,length,input ? 10u : 8u) ||
        pxieTomicKeys(input,ohms,0,filterMHz,rangeMV,0,&k) != PXIeTomicOK) return 0;
    const uint32_t back = 4*4*3*(ohms==50 ? 2*8 : 11);
    const double slope = pxieTomicF32(data,k.slope);
    const double span = pxieTomicF32(data,k.range-back), same = pxieTomicF32(data,k.range);
    const double origin = pxieTomicF32(data,k.zero-back), other = pxieTomicF32(data,k.zero);
    const uint32_t mid = pxieTomicU32(data,k.mid-back), pair = pxieTomicU32(data,k.mid);
    if (!(slope >= 100.0 && slope <= 2000000.0) || !(span > 0.0) || !(same > 0.0) || mid > 65535 || pair > 65535)
        return 0;
    // Same amplifier, same reference. A row that disagrees with the
    // two-input row by more than 5% is blank or not this quantity.
    const double centre = origin-((double)dac-(double)mid)/slope;
    const double shift = centre-(other-((double)dac-(double)pair)/slope);
    if (!(span >= 0.95*same && span <= 1.05*same) ||
        !(shift >= -0.05*same && shift <= 0.05*same)) return 0;
    *range = span;
    *zero = centre;
    return 1;
}
static inline int pxieTomicOneScale(const uint8_t *data,size_t length,uint32_t input,
                                    uint32_t filterMHz,uint32_t rangeMV,uint32_t dac,double *range,double *zero) {
    return pxieTomicOneScaleForLoad(data,length,input,filterMHz,rangeMV,dac,1000000,range,zero);
}

// Automatic compensation, no override or special route. The normal
// 50-ohm path asks the runtime for its highest (50 V) lookup key.
// Each 1 MOhm preset uses the capacitor row for the selected attenuator.
typedef struct { uint32_t offset, keyMV, code; } PXIeTomicCompensation;
static inline int pxieTomicCompensation(const uint8_t *data, size_t length,
        uint32_t input, uint32_t ohm, uint32_t rangeMV, PXIeTomicCompensation *result) {
    PXIeTomicKeys unused;
    if (!data || !result || length != 0x7000 ||
        pxieTomicKeys(input,ohm,0,0,rangeMV,0,&unused) != PXIeTomicOK) return 0;
    const uint32_t bucket = ohm==50 || rangeMV>=20000 ? 2 : rangeMV>=2000 ? 1 : 0;
    PXIeTomicCompensation value;
    value.offset = 692+4*(3*input+bucket);
    value.keyMV = bucket==0 ? 50 : bucket==1 ? 2000 : 20000;
    value.code = pxieTomicU32(data,value.offset);
    if (value.code > 65535) return 0;
    *result = value;
    return 1;
}

static inline double pxieTomicOffsetBound(uint32_t ohm, uint32_t rangeMV) {
    if (rangeMV <= 1000) return 0.5;
    if (ohm == 50) return rangeMV == 2000 ? 1.5 : 0.0;
    return rangeMV <= 10000 ? 5.0 : rangeMV == 20000 ? 30.0 : 15.0;
}

// Return 0 for an unusable slope or midpoint. Reject implausible values
// before conversion to integer, including NaN, infinities and subnormals.
// The bounds below are guards for this experimental path, not NI tolerances.
static inline int pxieTomicComparator(const uint8_t *data, uint32_t midKey,
        uint32_t slopeKey, double span, double center, double volts,
        int hysteresisDirection, uint32_t *code, double *actual) {
    const double slope = pxieTomicF32(data,slopeKey);
    const uint32_t mid = pxieTomicU32(data,midKey);
    if (!(slope >= 1000.0 && slope <= 5000.0) || mid < 512 || mid > 3584) return 0;
    if (hysteresisDirection) {
        const double margin = (span/slope)*slope*0.0275;
        volts += hysteresisDirection > 0 ? margin : -margin;
    }
    const double delta = (center-volts)*(slope/span);
    const double target = (mid-delta)+0.5;
    *code = target <= 0 ? 0 : target >= 4095 ? 4095 : (uint32_t)target;
    *actual = center-(span/slope)*((double)mid-*code);
    return 1;
}

// Use only the front-end part for the non-triggering input. A fault in
// an unused comparator must not invalidate this channel's offset model.
static inline PXIeTomicPlan pxieTomicFront(const uint8_t *data, size_t length,
        uint32_t input, uint32_t ohm, uint32_t ac, uint32_t filterMHz, uint32_t rangeMV,
        double offset, uint32_t rising, double level) {
    PXIeTomicPlan r;
    __builtin_memset(&r,0,sizeof(r));
    if (!data || length != 0x7000) return r;
    r.status = pxieTomicKeys(input,ohm,ac,filterMHz,rangeMV,rising,&r.keys);
    if (r.status != PXIeTomicOK) return r;
    r.bandMHz = filterMHz ? filterMHz : ohm == 50 ? 500 : 300;
    r.adc = input*2;
    const double span = rangeMV / 1000.0;
    const double bound = pxieTomicOffsetBound(ohm,rangeMV);
    r.status = PXIeTomicOffsetLimit;
    if (!(offset >= -bound && offset <= bound)) return r;
    const double lower = offset - 0.5*span, upper = offset + 0.5*span;
    r.status = PXIeTomicLevelLimit;
    if (!(level >= lower && level <= upper)) return r;
    r.status = PXIeTomicFrontData;
    const uint32_t mid = pxieTomicU32(data,r.keys.mid);
    const double zero = pxieTomicF32(data,r.keys.zero);
    const double gain = pxieTomicF32(data,r.keys.slope);
    const double range = pxieTomicF32(data,r.keys.range);
    if (!(mid >= 8192 && mid <= 57344 && zero >= -span && zero <= span &&
          range >= span*0.5 && range <= span*1.5 &&
          gain >= 32.0 && gain <= 2000000.0)) return r;
    const double delta = (zero-(upper+lower)*0.5)*gain;
    const double target = (delta+mid)+0.5;
    r.status = PXIeTomicOffsetLimit;
    if (!(target >= 0 && target < 65536)) return r;
    r.offsetDAC = (uint32_t)target;
    r.actualRange = range;
    r.actualOffset = ((double)mid-r.offsetDAC)/gain+zero;
    r.offsetSlope = gain;
    r.status = PXIeTomicOK;
    return r;
}

// NI 26.8 edge mode 0x2773 uses a zero request for its default width.
// A positive width leaves the active comparator at the requested level.
// The channel-dependent margin in pxieTomicComparator still applies.
static inline PXIeTomicPlan pxieTomicResolveWidth(const uint8_t *data, size_t length,
        uint32_t input, uint32_t ohm, uint32_t ac, uint32_t filterMHz, uint32_t rangeMV,
        double offset, uint32_t rising, double level, double requestedWidth) {
    PXIeTomicPlan r = pxieTomicFront(data,length,input,ohm,ac,filterMHz,rangeMV,offset,rising,level);
    if (r.status != PXIeTomicOK) return r;
    const double range = r.actualRange, span = rangeMV / 1000.0;
    const double lower = offset - 0.5*span, upper = offset + 0.5*span;
    if (!(requestedWidth>=0 && requestedWidth<=span &&
          (requestedWidth==0 || (rising ? level-requestedWidth>=lower : level+requestedWidth<=upper)))) {
        r.status=PXIeTomicLevelLimit;
        return r;
    }
    const double width = requestedWidth>0 ? requestedWidth : (upper-lower)*0.025;
    const double lo = rising ? (level-width < lower ? lower : level-width) : level;
    const double hi = rising ? level : (level+width > upper ? upper : level+width);
    r.status = PXIeTomicTriggerData;
    if (!pxieTomicComparator(data,r.keys.lowMid,r.keys.lowSlope,range,r.actualOffset,
                             lo,rising ? -1 : 0,&r.lowDAC,&r.lowV) ||
        !pxieTomicComparator(data,r.keys.highMid,r.keys.highSlope,range,r.actualOffset,
                             hi,rising ? 0 : 1,&r.highDAC,&r.highV)) return r;
    if (r.lowV < r.highV) r.status = PXIeTomicOK;
    return r;
}

static inline PXIeTomicPlan pxieTomicResolve(const uint8_t *data, size_t length,
        uint32_t input, uint32_t ohm, uint32_t ac, uint32_t filterMHz, uint32_t rangeMV,
        double offset, uint32_t rising, double level) {
    return pxieTomicResolveWidth(data,length,input,ohm,ac,filterMHz,rangeMV,offset,rising,level,0);
}

// Full-rate disconnected test. A single integer carries a bounded choice,
// never a comparator code. Slots cover -40...40 mV at 5 mV per step,
// with input and falling polarity as the low two bits of the zero-based slot.
typedef struct { uint32_t input, rising; int32_t levelMV; } PXIeTomicEdgeChoice;
static inline int pxieTomicEdgeChoice(uint64_t key, PXIeTomicEdgeChoice *result) {
    if (!result || key<1 || key>68) return 0;
    const uint32_t slot=(uint32_t)(key-1);
    result->input=slot&1;
    result->rising=(slot&2)==0;
    result->levelMV=((int32_t)(slot/4)-8)*5;
    return 1;
}

// Keep both thresholds inside the +/- one-eighth span stimulus, including the
// NI-reconstructed hysteresis and independent rounding of the DACs.
// The qualified sweep pins a complete front-end preset. Historical
// captures must still recompute their original row on a newer host.
enum { PXIeTomicTestFilterMHz = 20 };
// Wider inputs use a different attenuator, calibration row and
// compensation capacitor. A client can choose only a complete preset.
static inline int pxieTomicTrialRange(uint64_t mv) {
    return mv==50 || mv==100 || mv==200 || mv==500 || mv==1000 || mv==2000 || mv==5000 || mv==10000 || mv==20000 || mv==50000;
}
// Wire format since v114. Upper two bits of the existing 16-bit range
// field select the bandwidth family. A zero tag keeps the earlier format.
// On the NI side an unrestricted high-Z channel uses filter 0 (300 MHz).
enum { PXIeTomicBandAPI=0x5160006d, PXIeTomicSmallAPI=0x51600079, PXIeTomic50mVAPI=0x5160007d };
// The highest attenuator cannot be expressed in 14 bits as millivolts.
// Keep all previous encodings and reserve two disjoint selectors. Physical
// range, calibration lookup and registry properties always use millivolts.
enum { PXIeTomicWideAPI=0x51600082, PXIeTomic20VKey=0x3001, PXIeTomic50VKey=0x3002 };
static inline uint32_t pxieTomicRangeCode(uint32_t mv) {
    return mv==20000 ? PXIeTomic20VKey:mv==50000 ? PXIeTomic50VKey:mv;
}
// k3573/k3578, at the boundary with the startup relay setting.
// 50 V retains range ID zero. The upper bank retains the capacitor key,
// even if neither DAC has to move.
static inline uint32_t pxieTomicTransitionUS(uint32_t mv,uint32_t dacUS) {
    return (mv==50000 ? 600u:650u) + (!dacUS && mv<20000 ? 6000u:dacUS);
}
typedef struct {
    uint32_t rangeMV, bandMHz, filterMHz;
} PXIeTomicPreset;

static inline int pxieTomicPreset(uint64_t key,uint64_t api,PXIeTomicPreset *out) {
    if (!out || key>0xffff || api<0x51600054 || api>PXIeStampAPI) return 0;
    const uint32_t tag=(uint32_t)key>>14, code=(uint32_t)key&0x3fff;
    const uint32_t range=code==PXIeTomic20VKey ? 20000u:code==PXIeTomic50VKey ? 50000u:code;
    if (!pxieTomicTrialRange(range) || tag==3 || (tag && api<PXIeTomicBandAPI) ||
        (range>=20000 && api<PXIeTomicWideAPI) ||
        (range==50 && api<PXIeTomic50mVAPI) ||
        (range<1000 && api<PXIeTomicSmallAPI) ||
        (range==10000 && api<0x5160005f) ||
        ((range==2000 || range==5000) && api<0x51600062)) return 0;
    const uint32_t band=(api<0x5160005d || tag==2) ? 300u : tag==1 ? 175u:20u;
    out->rangeMV=range;
    out->bandMHz=band;
    out->filterMHz=band==300 ? 0:band;
    return 1;
}

// A live request can only encode a complete preset.
static inline uint32_t pxieTomicLivePreset(uint64_t mv,uint64_t band) {
    if (!pxieTomicTrialRange(mv)) return 0;
    const uint32_t code=pxieTomicRangeCode((uint32_t)mv);
    switch (band) {
        case 20: return code;
        case 175: return code|0x4000u;
        case 300: return code|0x8000u;
        default: return 0;
    }
}
// The two inputs may use different high-impedance spans and filters.
// A distinct selector space keeps normal same-preset keys unambiguous.
// Only APIs which explicitly opt in may unpack two settings. The old
// pxieTomicPreset decoder still rejects every dual-preset selector.
enum { PXIeDualPresetAPI=0x51600090, PXIeDualPresetBase=0xd000u, PXIePresets=30 };
static inline uint32_t pxieTomicPresetAt(uint32_t i) {
    if (i>=PXIePresets) return 0;
    const uint32_t ranges[10]={50,100,200,500,1000,2000,5000,10000,20000,50000};
    return pxieTomicRangeCode(ranges[i%10]) | ((i/10)<<14);
}
static inline uint32_t pxieTomicSweepKey(uint64_t first,uint64_t second,uint64_t api) {
    PXIeTomicPreset checked;
    if (!pxieTomicPreset(first,api,&checked) || !pxieTomicPreset(second,api,&checked)) return 0;
    if (first==second) return (uint32_t)first;
    if (api<PXIeDualPresetAPI) return 0;
    uint32_t a=PXIePresets,b=PXIePresets;
    for (uint32_t i=0;i<PXIePresets;++i) {
        const uint32_t item=pxieTomicPresetAt(i);
        if (first==item) a=i;
        if (second==item) b=i;
    }
    if (a>=PXIePresets || b>=PXIePresets) return 0;
    return PXIeDualPresetBase+a*PXIePresets+b;
}
static inline uint32_t pxieTomicSweepMember(uint64_t key,uint64_t api,uint32_t input) {
    if (input>1) return 0;
    PXIeTomicPreset checked;
    if (key<PXIeDualPresetBase) return pxieTomicPreset(key,api,&checked) ? (uint32_t)key:0;
    if (api<PXIeDualPresetAPI || api>PXIeStampAPI ||
        key>=PXIeDualPresetBase+PXIePresets*PXIePresets) return 0;
    const uint32_t pair=(uint32_t)key-PXIeDualPresetBase;
    const uint32_t a=pair/PXIePresets,b=pair%PXIePresets;
    return a==b ? 0:pxieTomicPresetAt(input ? b:a);
}

// Fixed DC offsets use integer steps of 1/32 of the actual requested
// span. The endpoints are the two settings already checked by the sweep.
// The ordinary centered preset has exactly one representation, including
// across older recordings. A client can never encode either raw DAC word.
enum { PXIePositionAPI=0x51600076, PXIePositionSteps=4 };
// Only the local two-record and single-board conditioned stream paths
// accept per-input coupling. The low selector remains the checked DC
// sweep. Bits 24 and 25 request the high-Z AC relays on inputs 0 and 1.
enum { PXIeCouplingAPI=0x51600085 };
typedef struct { int32_t first, second; uint32_t preset, acMask, loadMask; } PXIeTomicPosition;

// Witness of the four issued latch commands. The fourth must clear all
// fields. The presence bit distinguishes AC/AC from earlier DC captures.
// This is command evidence only; no physical contact feedback is implied.
static inline uint32_t pxieTomicLatchProof(uint32_t mask) {
    if (!mask) return 0;
    if (mask>3) return 0xffffffffu;
    const uint32_t a=mask&1 ? 0u:2u,b=mask&2 ? 0u:8u;
    return 0x1000u | a | ((a|b)<<4) | (b<<8);
}

static inline uint32_t pxieTomicPositionKey(uint32_t preset,int32_t first,int32_t second) {
    PXIeTomicPreset profile;
    if (!pxieTomicPreset(preset,PXIeStampAPI,&profile) ||
        first < -4 || first > 4 || second < -4 || second > 4) return 0;
    if (!first && !second) return preset;
    const uint32_t index=(uint32_t)((first+4)*9+second+4);
    return ((128u+index)<<16) | preset;
}

static inline uint32_t pxieTomicCoupledKey(uint32_t preset,int32_t first,int32_t second,uint32_t acMask) {
    const uint32_t base=pxieTomicPositionKey(preset,first,second);
    if (!base || acMask>3) return 0;
    return base|(acMask<<24);
}

static inline int pxieTomicPositionTagValid(uint64_t tag,uint64_t api) {
    if (tag>0x3ff || (tag>=256 && (api<PXIeCouplingAPI || api>PXIeStampAPI))) return 0;
    const uint32_t steps=(uint32_t)tag&255;
    return !steps || (api>=PXIePositionAPI && steps>=128 && steps<=208 && steps!=168);
}

// The journal separately requires a successful preset and table check on
// each endpoint. A paired stream cannot borrow its peer's position.
enum { PXIeStreamLoadAPI=0x51600088, PXIeDuoPositionAPI=0x5160008d };
static inline int pxieTomicStreamTagValid(uint64_t tag,uint64_t api) {
    return tag<=0xfff && (!(tag>>10) || (api>=PXIeStreamLoadAPI && api<=PXIeStampAPI)) &&
           pxieTomicPositionTagValid(tag&0x3ffu,api);
}

static inline int pxieTomicDuoTagValid(uint64_t tag,uint64_t api) {
    return !tag || (api>=PXIeDuoPositionAPI && api<=PXIeStampAPI && pxieTomicStreamTagValid(tag,api));
}

static inline int pxieTomicPosition(uint64_t key,uint64_t api,PXIeTomicPosition *out) {
    const uint32_t preset=(uint32_t)key&0xffff;
    PXIeTomicPreset checked;
    if (!out || key>0xffffffffull || !pxieTomicPreset(preset,api,&checked)) return 0;
    const uint32_t tag=(uint32_t)(key>>16);
    if (!pxieTomicPositionTagValid(tag,api)) return 0;
    const int32_t index=(int32_t)(tag&255);
    const int32_t row=index ? index-128:40;
    out->acMask=tag>>8;
    out->loadMask=0;
    out->preset=preset;
    out->first=row/9-4;
    out->second=row%9-4;
    return 1;
}

// The 2 V step preset also applies to short DMA records from v249. Versioned replay must preserve
// both comparator words of older captures, even with the same card table.
// No user client can supply a hysteresis width or change the driver API.
static inline uint32_t pxieTomicFullWidthMV(uint64_t api, uint32_t rangeMV) {
    return api>=0x51600066 && rangeMV==2000 ? 90 : 0;
}
// Keep the stimulus and the rearm threshold on opposite sides even at
// the largest requested level. Use at most 4% of the span, in 5 mV steps.
static inline int32_t pxieTomicInternalLimitMV(uint32_t mv) {
    return !pxieTomicTrialRange(mv) ? -1 : mv>=1000 ? 40 : (int32_t)(mv/125)*5;
}
static inline int pxieTomicEdgePlanForAPI(const uint8_t *data, size_t length,
        uint64_t key, uint32_t filterMHz, uint32_t rangeMV, uint64_t api, PXIeTomicPlan *result) {
    if (!pxieTomicTrialRange(rangeMV) || api>PXIeStampAPI ||
        (rangeMV>=20000 && api<PXIeTomicWideAPI) ||
        (rangeMV==50 && api<PXIeTomic50mVAPI) ||
        (rangeMV<1000 && api<PXIeTomicSmallAPI) ||
        (api<PXIeTomicBandAPI && ((rangeMV!=1000 && filterMHz!=20) || filterMHz==175))) return 0;
    const double scale=rangeMV/1000.0;
    PXIeTomicEdgeChoice choice;
    if (!result || (filterMHz!=20 && filterMHz!=175 && filterMHz!=0) || !pxieTomicEdgeChoice(key,&choice)) return 0;
    const int32_t limit=pxieTomicInternalLimitMV(rangeMV);
    if (choice.levelMV < -limit || choice.levelMV > limit) return 0;
    const double level=choice.levelMV/1000.0;
    const double width=pxieTomicFullWidthMV(api,rangeMV)/1000.0;
    const double extra=width>0 ? width-0.025*scale : 0;
    const PXIeTomicPlan p=pxieTomicResolveWidth(data,length,choice.input,1000000,0,filterMHz,rangeMV,
                                                0,choice.rising,level,width);
    const double active=choice.rising ? p.highV:p.lowV;
    if (p.status!=PXIeTomicOK || p.adc!=choice.input*2 || p.bandMHz!=(filterMHz ? filterMHz : 300u) ||
        !(p.actualRange>=0.75*scale && p.actualRange<=1.25*scale) ||
        !(p.actualOffset>=-0.001*scale && p.actualOffset<=0.001*scale) ||
        p.offsetDAC<24576 || p.offsetDAC>40960 || p.lowDAC<1024 || p.lowDAC>3072 ||
        p.highDAC<1024 || p.highDAC>3072 || !(p.lowV>=-0.101*scale && p.highV<=0.101*scale) ||
        !(active>=level-0.0007*scale && active<=level+0.0007*scale) ||
        !(p.highV-p.lowV>=0.044*scale+extra && p.highV-p.lowV<=0.061*scale+extra)) return 0;
    *result=p;
    return 1;
}
// The four-record, wideband A1 clock train alone has a deeper rearm
// threshold. Its rising trigger, input, filter and 0 mV level stay fixed.
// A host request cannot supply a width. v302 and ordinary local bursts
// use the previous plan even with the same 1 Vpp front and trigger.
static inline int pxieTomicPilotPlan(const uint8_t *data, size_t length,
        uint64_t api, PXIeTomicPlan *result) {
    PXIeTomicPlan standard;
    if (!result || api<PXIePilotReturnAPI ||
        !pxieTomicEdgePlanForAPI(data,length,34,0,1000,api,&standard)) return 0;
    const PXIeTomicPlan p=pxieTomicResolveWidth(data,length,1,1000000,0,0,1000,0,1,0,0.060);
    if (p.status!=PXIeTomicOK || p.adc!=2 || p.bandMHz!=300 ||
        p.offsetDAC!=standard.offsetDAC || p.highDAC!=standard.highDAC ||
        p.lowDAC<1024 || p.lowDAC>=standard.lowDAC ||
        !(p.lowV>=-0.096 && p.lowV<=-0.081 &&
          p.highV-p.lowV>=0.079 && p.highV-p.lowV<=0.096)) return 0;
    *result=p;
    return 1;
}
static inline int pxieTomicEdgePlanForRange(const uint8_t *data, size_t length,
        uint64_t key, uint32_t filterMHz, uint32_t rangeMV, PXIeTomicPlan *result) {
    return pxieTomicEdgePlanForAPI(data,length,key,filterMHz,rangeMV,PXIeStampAPI,result);
}
static inline int pxieTomicEdgePlanForFilter(const uint8_t *data, size_t length,
        uint64_t key, uint32_t filterMHz, PXIeTomicPlan *result) {
    return pxieTomicEdgePlanForRange(data,length,key,filterMHz,1000,result);
}
static inline int pxieTomicEdgePlan(const uint8_t *data, size_t length,
                                    uint64_t key, PXIeTomicPlan *result) {
    return pxieTomicEdgePlanForFilter(data,length,key,PXIeTomicTestFilterMHz,result);
}

