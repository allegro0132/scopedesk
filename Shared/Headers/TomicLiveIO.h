#pragma once
#include "TomicSense.h"
#include "TomicTriggerFilter.h"

// Versioned, semantic options. Only the signed host supplies this extra
// scalar. Zero always means the original local, unfiltered receiver.
// No pin is driven by a default or by decoding an input name.
enum {
    PXIeFrontLocal=0, PXIeFrontTRIG=1, PXIeFrontPFI0=2, PXIeFrontPFI1=3,
    PXIeFrontOff=0, PXIeFrontAdvanceReady=1, PXIeFrontStartReady=2,
    PXIeFrontStarted=3, PXIeFrontDone=4, PXIeFrontEndRecord=5,
    PXIeFrontArmReady=6, PXIeFrontReferenceReady=7
};

static inline uint32_t pxieLiveIOKey(uint32_t source, uint32_t filter, uint32_t pin,
                                    uint32_t event, uint32_t clockOut) {
    if (source>3 || filter>2 || pin>1 || event>7 || clockOut>1 || (pin && !event) ||
        (source>=2 && (filter || (event && pin==source-2)))) return UINT32_MAX;
    const uint32_t flags=source|(filter<<2)|(pin<<4)|(event<<5)|(clockOut<<8);
    return flags ? 0x51600000u|flags : 0;
}

typedef struct {
    uint32_t source, filter, pin, event, clockOut, digital, bnc;
    uint32_t mux, routeRising, low, high, bias, cap;
    int32_t levelUV;
    uint32_t widthUV;
    double tripModel, resetModel;
} PXIeLiveIOPlan;

static inline int pxieLiveIOSetting(uint64_t code, uint32_t key, PXIeLiveIOPlan *result) {
    const uint32_t source=code&3, filter=(code>>2)&3, pin=(code>>4)&1;
    const uint32_t event=(code>>5)&7, clk=(code>>8)&1;
    PXIeSenseChoice setting;
    const uint32_t width=pxieInputHysteresisPercent(key);
    if (!result || code!=pxieLiveIOKey(source,filter,pin,event,clk) ||
        !pxieInputLevel(key,1000,&setting) || setting.input>1 || setting.rising>1 ||
        (source && setting.input) || (source>=2 && (setting.levelUV || width)) ||
        setting.levelUV%2500 || setting.levelUV < -250000 || setting.levelUV > 250000) return 0;
    __builtin_memset(result,0,sizeof *result);
    result->source=source;
    result->filter=filter;
    result->pin=pin;
    result->event=event;
    result->clockOut=clk;
    result->digital=source>=2;
    result->bnc=source==PXIeFrontTRIG;
    result->mux=filter==PXIeTriggerRejectHF ? 1u:filter==PXIeTriggerRejectLF ? 3u:2u;
    result->routeRising=setting.rising^(filter==PXIeTriggerRejectHF);
    const int32_t scale=result->bnc ? 10:1;
    result->levelUV=setting.levelUV*scale;
    result->widthUV=result->digital ? 0:(width ? width*10000u : 25000u)*(uint32_t)scale;
    return 1;
}

// Calibrate the comparator against this module. Slot 2 never becomes a
// sampled vector. PFI inputs are digital and have no analog level or TDC.
static inline int pxieLiveIOPlan(const uint8_t *data, size_t length, uint32_t code,
                                 uint32_t key, PXIeLiveIOPlan *result) {
    PXIeSenseChoice s;
    PXIeLiveIOPlan io;
    if (!data || length!=0x7000 || !result || !pxieLiveIOSetting(code,key,&io) ||
        !pxieInputLevel(key,1000,&s)) return 0;
    if (io.bnc) {
        PXIeTomicBNC trig;
        if (!pxieTomicTrigBNC(data,length,1000000,0,s.rising,io.levelUV/1000,
                              io.widthUV/1000,&trig) ||
            trig.relay.word!=0x4031f56deull || trig.relay.latch!=2 ||
            trig.levels.offsetDAC<8192 || trig.levels.offsetDAC>57344) return 0;
        io.bias=trig.levels.offsetDAC;
        io.cap=trig.capacitor.code;
    }
    if (!io.digital) {
        const PXIeTomicInput c={1000000,0,io.bnc ? 0u:20u,io.bnc ? 10000u:1000u,0.0};
        PXIeTomicFilterPlan f;
        if (!pxieTomicTriggerFilter(data,length,c,io.bnc ? 2u:s.input,s.rising,io.filter,
                  io.levelUV/1e6,io.widthUV/1e6,&f) || f.mux!=io.mux ||
            f.routeRising!=io.routeRising || (io.bnc && io.bias!=f.offsetDAC) ||
            !f.lowDAC || !f.highDAC || f.lowDAC>=4095 || f.highDAC>=4095) return 0;
        io.low=f.lowDAC;
        io.high=f.highDAC;
        io.tripModel=s.rising ? f.upperModel:f.lowerModel;
        io.resetModel=s.rising ? f.lowerModel:f.upperModel;
    }
    *result=io;
    return 1;
}
