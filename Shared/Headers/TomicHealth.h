#pragma once
#include "TomicTables.h"

// Independent, read-only checks for a verified mode-4 table. A clean mask
// does not certify voltage, timebase or calibration date. Thresholds from
// the calibration routine and implementation guards have separate flags.
enum {
    PXIeHealthSelection = 1u<<0,
    PXIeHealthRange = 1u<<1, PXIeHealthResidual = 1u<<2,
    PXIeHealthFrontGuard = 1u<<3, PXIeHealthCenter = 1u<<4,
    PXIeHealthLowSlope = 1u<<5, PXIeHealthLowMid = 1u<<6, PXIeHealthLowGuard = 1u<<7,
    PXIeHealthHighSlope = 1u<<8, PXIeHealthHighMid = 1u<<9, PXIeHealthHighGuard = 1u<<10,
    PXIeHealthTDC = 1u<<11, PXIeHealthEndpoints = 1u<<12, PXIeHealthTrim = 1u<<13,
    PXIeHealthCaps = 1u<<14, PXIeHealthDelay = 1u<<15
};

// Bounds of the original positive double that can round to this float.
// Called for finite, nonnegative data only. The closed hull also accepts
// ties, since the table writer's tie rule has not been established.
static inline double pxieTomicBoundary(double v, int upper) {
    const float f=(float)v;
    uint32_t bits;
    __builtin_memcpy(&bits,&f,sizeof bits);
    if (v==0) return upper ? 0x1p-150 : -0x1p-150;
    if (upper && bits==0x7f7fffff) return (v+0x1p128)*0.5;
    if (upper) ++bits; else --bits;
    float adjacent;
    __builtin_memcpy(&adjacent,&bits,sizeof adjacent);
    return (v+(double)adjacent)*0.5;
}

static inline uint32_t pxieTomicComparatorHealth(uint32_t mid,double slope,uint32_t rising) {
    uint32_t bad=0;
    if (!(slope>=1.0 && slope<=2640.0)) bad|=PXIeHealthLowSlope;
    else {
        // The calibration manager applies this shift once, before storing
        // a falling-edge midpoint. Never add it to a live comparator code.
        const double lo=slope==1.0 ? slope : pxieTomicBoundary(slope,0);
        const double hi=slope==2640.0 ? slope : pxieTomicBoundary(slope,1);
        const uint32_t first=rising ? 0 : (uint32_t)(0.035*lo);
        const uint32_t last=rising ? 0 : (uint32_t)(0.035*hi);
        if (mid<1536+first || mid>2560+last) bad|=PXIeHealthLowMid;
    }
    if (!(mid>=512 && mid<=3584 && slope>=1000 && slope<=5000)) bad|=PXIeHealthLowGuard;
    return bad;
}

static inline uint32_t pxieTomicHealth(const uint8_t *data,size_t length,
        uint32_t input,uint32_t ohm,uint32_t ac,uint32_t filterMHz,uint32_t rangeMV,uint32_t rising) {
    PXIeTomicKeys k;
    if (!data || length!=0x7000 || ac>1 ||
        pxieTomicKeys(input,ohm,ohm==1000000 ? 0:ac,filterMHz,rangeMV,rising,&k)!=PXIeTomicOK)
        return PXIeHealthSelection;
    const uint32_t mid=pxieTomicU32(data,k.mid);
    const double span=pxieTomicF32(data,k.range), zero=pxieTomicF32(data,k.zero);
    const double gain=pxieTomicF32(data,k.slope), req=rangeMV/1000.0;
    uint32_t bad=0;
    if (!(span>0 && __builtin_isfinite(span))) bad|=PXIeHealthRange;
    else {
        const double lo=pxieTomicBoundary(span,0), hi=pxieTomicBoundary(span,1);
        const double upper=hi<1.5*req ? hi:1.5*req;
        if (hi<req || lo>1.5*req) bad|=PXIeHealthRange;
        if (!__builtin_isfinite(zero) || pxieTomicBoundary(zero<0 ? -zero:zero,0)>0.1*upper)
            bad|=PXIeHealthResidual;
    }
    if (!(mid>=8192 && mid<=57344 && zero>=-req && zero<=req &&
          span>=req*0.5 && span<=req*1.5 && gain>=32 && gain<=2000000)) bad|=PXIeHealthFrontGuard;
    else {
        const double target=zero*gain+mid+0.5;
        if (!(target>=0 && target<65536)) bad|=PXIeHealthCenter;
    }
    bad|=pxieTomicComparatorHealth(pxieTomicU32(data,k.lowMid),pxieTomicF32(data,k.lowSlope),rising);
    bad|=pxieTomicComparatorHealth(pxieTomicU32(data,k.highMid),pxieTomicF32(data,k.highSlope),rising)<<3;
    PXIeTomicTDC t;
    if (!pxieTomicTDC(data,length,&t)) bad|=PXIeHealthTDC;
    else if (t.minCode<60 || t.maxCode>200) bad|=PXIeHealthEndpoints;
    PXIeTomicTrim adc;
    for (unsigned i=0;i<2;++i)
        if (!pxieTomicTrim(data,length,input*2+i,&adc)) bad|=PXIeHealthTrim;
    PXIeTomicCompensation cap;
    if (!pxieTomicCompensation(data,length,input,ohm,rangeMV,&cap)) bad|=PXIeHealthCaps;
    if (!__builtin_isfinite(pxieTomicF32(data,8048+4*(2*input+rising)))) bad|=PXIeHealthDelay;
    return bad;
}

