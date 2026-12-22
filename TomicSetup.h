#pragma once
#include "TomicHealth.h"

// Offline planning only. No register locations, DMA addresses or client
// methods. All controls for one digitizer come from the same verified
// numeric image. A completed plan never implies that it has been applied.
typedef struct {
    uint32_t ohm, ac, filterMHz, rangeMV;
    double offsetV;
} PXIeTomicInput;

typedef struct {
    uint64_t word;
    uint32_t rangeID, bandwidthID, latch;
    // firstTimerUS excludes DAC updates and the final 50-ohm wait.
    // jointTimerUS initially assumes both DACs change. pxieTomicSetup
    // refines it using this board's numeric image.
    uint32_t firstTimerUS, jointTimerUS, transitions;
} PXIeTomicRelay;

static inline int pxieTomicRelay(PXIeTomicInput c, PXIeTomicRelay *out) {
    if (!out || c.ac>1 || (c.ohm!=50 && c.ohm!=1000000)) return 0;
    const int fifty=c.ohm==50;
    uint64_t high,low;
    uint32_t id;
    switch (c.rangeMV) {
        case    50: id=30; high=0x10111f56dc; low=0x10101fd6dd; break;
        case   100: id=27; high=0x10031f56dc; low=0x10021fd6dd; break;
        case   200: id=24; high=0x08091f56dc; low=0x08081fd6dd; break;
        case   500: id=20; high=0x04111f56dc; low=0x04101fd6dd; break;
        case  1000: id=17; high=0x04031f56dc; low=0x04021fd6dd; break;
        case  2000: id=14; high=0x08091f56de; low=0x04201fd6dd; break;
        case  5000: id=10; high=0x04111f56de; low=0x04021fd6dd; break;
        case 10000: id=7;  high=0x04031f56de; low=0; break;
        case 20000: id=4;  high=0x08091fd6dd; low=0; break;
        case 50000: id=0;  high=0x04111fd6dd; low=0; break;
        default: return 0;
    }
    if (fifty && !low) return 0;
    PXIeTomicRelay r;
    r.word=fifty ? low:high;
    switch (c.filterMHz) {
        case 0: r.bandwidthID=fifty ? 19:18; break;
        case 20: r.bandwidthID=6; r.word|=1ull<<30; break;
        case 175: r.bandwidthID=15; r.word|=1ull<<31; break;
        default: return 0;
    }
    r.rangeID=id;
    r.latch=(c.ac ? 0u:2u) | (uint32_t)(fifty && c.rangeMV>=2000);
    r.transitions=fifty ? 2:1;
    r.firstTimerUS=fifty ? 2650:c.rangeMV==50000 ? 600:c.rangeMV==20000 ? 650:6650;
    r.jointTimerUS=fifty ? 42650+1000:c.rangeMV==50000 ? 40600:40650;
    *out=r;
    return 1;
}

typedef struct {
    PXIeTomicRelay relay;
    PXIeTomicPlan numeric;
    PXIeTomicCompensation compensation;
    uint32_t issues;
} PXIeTomicPath;

typedef struct {
    PXIeTomicPath path[2];
    PXIeTomicTrim adc[4];
    PXIeTomicTDC tdc;
    uint32_t ready, source, rising, latch, relayTimeUS;
} PXIeTomicSetup;

// Every value sent to the preview, including compensation and ADC trims,
// is resolved internally. Level is a voltage relative to zero, independent
// of the selected input center. The peer has no comparator configuration.
static inline PXIeTomicSetup pxieTomicSetup(const uint8_t *data,size_t length,
        PXIeTomicInput first,PXIeTomicInput second,uint32_t source,uint32_t rising,double level) {
    PXIeTomicSetup s;
    __builtin_memset(&s,0,sizeof s);
    if (!data || length!=0x7000 || source>1 || rising>1) return s;
    int valid=1;
    s.source=source;
    s.rising=rising;
    for (uint32_t i=0;i<2;++i) {
        const PXIeTomicInput c=i ? second:first;
        PXIeTomicPath *p=&s.path[i];
        p->issues=pxieTomicHealth(data,length,i,c.ohm,c.ac,c.filterMHz,c.rangeMV,rising);
        if (i!=source) p->issues&=PXIeHealthSelection|PXIeHealthRange|PXIeHealthResidual|
            PXIeHealthFrontGuard|PXIeHealthCenter|PXIeHealthTrim|PXIeHealthCaps;
        if (!pxieTomicRelay(c,&p->relay)) {
            valid=0;
            continue;
        }
        // The physical AC relay is independent of the high-Z row alias.
        const uint32_t ac=c.ohm==50 ? c.ac:0;
        if (i==source)
            p->numeric=pxieTomicResolve(data,length,i,c.ohm,ac,c.filterMHz,c.rangeMV,c.offsetV,rising,level);
        else
            p->numeric=pxieTomicFront(data,length,i,c.ohm,ac,c.filterMHz,c.rangeMV,c.offsetV,rising,c.offsetV);
        if (!pxieTomicCompensation(data,length,i,c.ohm,c.rangeMV,&p->compensation) ||
            p->issues || p->numeric.status!=PXIeTomicOK) valid=0;
    }
    if (!valid || !pxieTomicTDC(data,length,&s.tdc)) return s;
    // k3573 skips the initial offset and compensation writes if the
    // requested words already equal the constructor values. A range-bank
    // change with neither DAC written can instead require 6000 us.
    for (unsigned i=0;i<2;++i) {
        PXIeTomicPath *p=&s.path[i];
        const int offset=p->numeric.offsetDAC!=0x8000;
        const int cap=p->compensation.code!=0;
        if (!offset && !cap)
            p->relay.jointTimerUS=p->relay.firstTimerUS+(p->relay.transitions==2 ? 1000:0);
        else
            p->relay.jointTimerUS-=(offset ? 0:30000)+(cap ? 0:10000);
    }
    for (uint32_t i=0;i<4;++i)
        if (!pxieTomicTrim(data,length,i,&s.adc[i])) return s;
    s.latch=s.path[0].relay.latch | (s.path[1].relay.latch<<2);
    s.relayTimeUS=s.path[0].relay.jointTimerUS+s.path[1].relay.jointTimerUS;
    s.ready=1;
    return s;
}
