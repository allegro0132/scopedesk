#pragma once
#include "TomicTrigBNC.h"

// Shared calculation for the NI-SCOPE 26.8 analog edge filters.
// The selectors below describe the pinned expert/driver ABI. The returned
// words are NOT user-client arguments. No route can be applied here.
enum { PXIeTriggerUnfiltered=0, PXIeTriggerRejectHF=1, PXIeTriggerRejectLF=2 };

typedef struct {
    uint32_t source, filter, sourceMask, coupling, mode, mux;
    uint32_t rising, routeRising, invertedScale;
    uint32_t offsetDAC, lowDAC, highDAC;
    PXIeTomicKeys keys;
    double span, offset, requestedCenter, comparatorCenter;
    double lowerRequest, upperRequest;
    double lowerModel, upperModel;
} PXIeTomicFilterPlan;

// c.ac belongs to the input relay. The trigger on CH0/CH1 has an independent
// coupling selector. Slot 2 instead takes both attributes from TRIG.
static inline int pxieTomicTriggerFilter(const uint8_t *data, size_t length,
        PXIeTomicInput c, uint32_t source, uint32_t rising, uint32_t filter,
        double levelV, double widthV, PXIeTomicFilterPlan *out) {
    if (!data || !out || length!=0x7000 || source>2 || rising>1 ||
        c.ac>1 || filter>PXIeTriggerRejectLF || !(widthV>=0.0)) return 0;
    const int bnc=source==2, high=filter==PXIeTriggerRejectHF, low=filter==PXIeTriggerRejectLF;
    const int ac=bnc && c.ac;
    if (ac && low) return 0; // No combined AC + LF reject on the product graph.

    PXIeTomicPlan base;
    if (bnc) {
        PXIeTomicBNC trig;
        if (c.filterMHz || c.offsetV!=0.0 ||
            !pxieTomicTrigBNC(data,length,c.ohm,c.ac,rising,0,0,&trig) ||
            trig.rangeMV!=c.rangeMV) return 0;
        base=trig.levels;
    } else {
        base=pxieTomicFront(data,length,source,c.ohm,c.ohm==50 ? c.ac:0,
                            c.filterMHz,c.rangeMV,c.offsetV,rising,c.offsetV);
        if (base.status!=PXIeTomicOK) return 0;
    }

    PXIeTomicFilterPlan r;
    __builtin_memset(&r,0,sizeof r);
    r.source=source;
    r.sourceMask=1u<<source;
    r.filter=filter;
    // Do not treat these internal IDs as public IVI enums. The AC+HF
    // combination shares the HF scale but has its own routing polarity.
    r.coupling=high ? (ac ? 10477u:10067u) : low ? 10075u : ac ? 10045u:10050u;
    r.mode=high ? (ac ? 6u:4u) : low ? 3u : ac ? 2u:1u;
    r.mux=high ? 1u : low ? 3u : 2u;
    r.rising=rising;
    r.routeRising=rising^(r.mode==4);
    r.invertedScale=(uint32_t)high;
    r.offsetDAC=base.offsetDAC;
    r.keys=base.keys;
    r.span=base.actualRange;
    r.offset=base.actualOffset;
    // 0x2931c0 uses the selected trigger attribute here. Even on the
    // TRIG BNC, AC+HF (10477) and AC (10045) take different branches.
    const int centered=r.mode==2 || r.mode==3;
    r.requestedCenter=centered ? 0.0:c.offsetV;
    r.comparatorCenter=centered ? 0.0:r.offset;
    const double half=c.rangeMV/2000.0;
    const double minV=r.requestedCenter-half,maxV=r.requestedCenter+half;
    if (!(levelV>=minV && levelV<=maxV &&
          widthV<=half*2 && (rising ? levelV-widthV>=minV : levelV+widthV<=maxV))) return 0;
    const double width=widthV>0.0 ? widthV:(maxV-minV)*0.025;
    r.lowerRequest=rising ? (levelV-width<minV ? minV:levelV-width):levelV;
    r.upperRequest=rising ? levelV:(levelV+width>maxV ? maxV:levelV+width);
    // The original level builder reverses both scale signs for HF reject
    // without swapping the EEPROM keys. These are register codes only.
    // Report neither an electrical trip point nor a hysteresis width here.
    const double center=r.comparatorCenter;
    const double a=high ? 2.0*center-r.lowerRequest:r.lowerRequest;
    const double b=high ? 2.0*center-r.upperRequest:r.upperRequest;
    double u,v;
    if (!pxieTomicComparator(data,r.keys.lowMid,r.keys.lowSlope,r.span,center,
                             a,rising ? -1:0,&r.lowDAC,&u) ||
        !pxieTomicComparator(data,r.keys.highMid,r.keys.highSlope,r.span,center,
                             b,rising ? 0:1,&r.highDAC,&v)) return 0;
    if (!high && !(u<v)) return 0;
    r.lowerModel=high ? 2.0*center-u:u;
    r.upperModel=high ? 2.0*center-v:v;
    *out=r;
    return 1;
}
