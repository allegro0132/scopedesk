#pragma once
#include "TomicSetup.h"

// Isolated comparison of two ready previews on one board in mode 4.
// Both ADC paths remain active, the expert selector stays at its default,
// and no compensation override or calibration mode is in use. The caller
// binds both previews to the same verified numeric image. No I/O.
typedef struct {
    uint32_t offset, compensation;
    uint32_t leave50, enter50;
    uint32_t settleUS;
} PXIeTomicPathChange;

typedef struct {
    PXIeTomicPathChange path[2];
    uint32_t valid, source, direction, levels;
    uint32_t serialCount, delayUS, relayMask, deferredMask;
} PXIeTomicUpdate;

static inline int pxieTomicComparable(const PXIeTomicSetup *s) {
    if (!s || s->ready!=1 || s->source>1 || s->rising>1 ||
        s->tdc.minCode>=s->tdc.maxCode || s->tdc.maxCode>255) return 0;
    for (unsigned i=0;i<2;++i) {
        const PXIeTomicPath *p=&s->path[i];
        if (p->issues || p->numeric.status!=PXIeTomicOK || p->relay.latch>3 ||
            (p->relay.transitions!=1 && p->relay.transitions!=2) ||
            p->numeric.offsetDAC>65535 || p->compensation.code>65535 ||
            p->numeric.highDAC>4095 || p->numeric.lowDAC>4095) return 0;
    }
    return 1;
}

static inline PXIeTomicUpdate pxieTomicUpdate(const PXIeTomicSetup *before, const PXIeTomicSetup *after) {
    PXIeTomicUpdate r;
    __builtin_memset(&r,0,sizeof r);
    if (!pxieTomicComparable(before) || !pxieTomicComparable(after) ||
        before->tdc.minCode!=after->tdc.minCode || before->tdc.maxCode!=after->tdc.maxCode) return r;
    for (unsigned i=0;i<4;++i) {
        const PXIeTomicTrim *a=&before->adc[i], *b=&after->adc[i];
        if (a->offset!=b->offset || a->phase!=b->phase || a->gain!=b->gain ||
            (a->gain|a->phase|a->offset)>1023) return r;
    }
    for (unsigned i=0;i<2;++i) {
        const PXIeTomicPath *a=&before->path[i], *b=&after->path[i];
        const PXIeTomicRelay *old=&a->relay, *next=&b->relay;
        PXIeTomicPathChange *d=&r.path[i];
        d->offset=a->numeric.offsetDAC!=b->numeric.offsetDAC;
        d->compensation=a->compensation.code!=b->compensation.code;
        d->leave50=old->transitions==2 && next->transitions==1;
        d->enter50=old->transitions==1 && next->transitions==2;
        // k3573 and k3578. The latch's low bit selects a range bank
        // on 50 ohms. The coupling lives in its second bit.
        d->settleUS=30000*d->offset+10000*d->compensation+
            600*((old->latch^next->latch)>>1)+50*(old->rangeID!=next->rangeID)+
            2000*(d->leave50+d->enter50);
        if (!d->offset && !d->compensation && a->compensation.keyMV!=b->compensation.keyMV)
            d->settleUS+=6000;
        r.delayUS+=d->settleUS+1000*(d->leave50+d->enter50);
        r.serialCount+=d->offset+d->compensation+2*(d->leave50+d->enter50);
        if (d->settleUS) {
            r.serialCount+=2;
            r.relayMask|=1u<<i;
        } else if (old->word!=next->word) {
            // A filter-only change can remain in the virtual shadow.
            // Never report a flush without seeing an emitted command.
            r.deferredMask|=1u<<i;
        }
    }
    r.source=before->source!=after->source;
    r.direction=before->rising!=after->rising;
    const PXIeTomicPlan *a=&before->path[before->source].numeric;
    const PXIeTomicPlan *b=&after->path[after->source].numeric;
    r.levels=a->lowDAC!=b->lowDAC || a->highDAC!=b->highDAC;
    if (r.source || r.direction || r.levels) {
        // k3626 reissues the source, all three slots and both thresholds.
        r.serialCount+=6;
        r.delayUS+=500*(r.source+r.levels);
        r.relayMask=3;
        r.deferredMask=0;
    }
    r.valid=1;
    return r;
}
