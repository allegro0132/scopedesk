#pragma once
#include "TomicSetup.h"

// Calculation only. On the two-input 5160 the TRIG BNC has an analog
// front end, but no sample vector. Keep it out of the CH0/CH1 request
// types. The fixed Live path only consumes a locally validated plan.
typedef struct {
    PXIeTomicPlan levels;
    PXIeTomicRelay relay;
    PXIeTomicCompensation capacitor;
    PXIeTomicTDC tdc;
    uint32_t rangeMV, delayKey;
    double delaySeconds, comparatorCenter;
} PXIeTomicBNC;

static inline int pxieTomicTrigBNC(const uint8_t *data, size_t length, uint32_t ohm,
        uint32_t ac, uint32_t rising, int32_t levelMV, uint32_t widthMV, PXIeTomicBNC *out) {
    if (!data || !out || length!=0x7000 || (ohm!=50 && ohm!=1000000) || ac>1 || rising>1)
        return 0;
    const int fifty=ohm==50;
    const uint32_t spanMV=fifty ? 5000 : 10000;
    const int32_t limit=(int32_t)spanMV/2;
    if (levelMV < -limit || levelMV > limit || widthMV>spanMV ||
        widthMV>(uint32_t)(rising ? levelMV+limit : limit-levelMV)) return 0;

    PXIeTomicBNC result;
    __builtin_memset(&result,0,sizeof result);
    result.rangeMV=spanMV;
    const PXIeTomicInput input={ohm,ac,0,spanMV,0.0};
    if (!pxieTomicRelay(input,&result.relay) || !pxieTomicTDC(data,length,&result.tdc)) return 0;
    PXIeTomicPlan *p=&result.levels;
    p->adc=3; // field 114 key only, no transfer channel
    p->bandMHz=fifty ? 500 : 300;
    PXIeTomicKeys *k=&p->keys;
    // The two-input product's slot 2 aliases mode 4 to mode 0. The
    // 1 MOhm AC and DC rows share a target. 50 Ohm retains coupling.
    const uint32_t rangeIndex=fifty ? 7 : 8;
    const uint32_t path=2*3+2; // mode 0, slot 2, last bandwidth
    const uint32_t pos=4*(fifty ? (2*path+ac)*8+rangeIndex : path*11+rangeIndex);
    k->mid=(fifty ? 8256 : 14016)+pos;
    k->range=(fifty ? 10176 : 15336)+pos;
    k->zero=(fifty ? 12096 : 16656)+pos;
    k->slope=388+4*(3*19+(fifty ? 0 : 8)+rangeIndex);
    result.capacitor.offset=692+4*(2*3+(fifty ? 2 : 1));
    result.capacitor.keyMV=fifty ? 20000 : 2000;
    result.capacitor.code=pxieTomicU32(data,result.capacitor.offset);
    if (result.capacitor.code>65535) return 0;

    const double span=spanMV/1000.0;
    const uint32_t mid=pxieTomicU32(data,k->mid);
    const double zero=pxieTomicF32(data,k->zero);
    const double gain=pxieTomicF32(data,k->slope);
    const double range=pxieTomicF32(data,k->range);
    // Same arithmetic guards as the centered input preview.
    if (!(mid>=8192 && mid<=57344 && zero>=-span && zero<=span &&
          range>=span*0.5 && range<=span*1.5 && gain>=32 && gain<=2000000)) return 0;
    const double target=zero*gain+mid+0.5;
    if (!(target>=0 && target<65536)) return 0;
    p->offsetDAC=(uint32_t)target;
    p->actualRange=range;
    p->offsetSlope=gain;
    p->actualOffset=((double)mid-p->offsetDAC)/gain+zero;
    // The NI trigger scale builder clears both offsets for AC coupling.
    result.comparatorCenter=ac ? 0.0 : p->actualOffset;

    const uint32_t edge=4*(2*2+rising);
    result.delayKey=8048+edge;
    result.delaySeconds=pxieTomicF32(data,result.delayKey);
    if (!(__builtin_fabs(result.delaySeconds)*2500000000.0<=2147483647.0)) return 0;
    k->lowMid=8128+edge;
    k->highMid=k->lowMid+32;
    k->lowSlope=k->lowMid+64;
    k->highSlope=k->highMid+64;
    const double v=levelMV/1000.0;
    const double width=widthMV ? widthMV/1000.0 : span*0.025;
    const double lo=rising ? (v-width < -0.5*span ? -0.5*span : v-width) : v;
    const double hi=rising ? v : (v+width > 0.5*span ? 0.5*span : v+width);
    if (!pxieTomicComparator(data,k->lowMid,k->lowSlope,range,result.comparatorCenter,
                             lo,rising ? -1 : 0,&p->lowDAC,&p->lowV) ||
        !pxieTomicComparator(data,k->highMid,k->highSlope,range,result.comparatorCenter,
                             hi,rising ? 0 : 1,&p->highDAC,&p->highV) ||
        !(p->lowV<p->highV)) return 0;
    p->status=PXIeTomicOK;
    *out=result;
    return 1;
}
