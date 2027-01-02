#pragma once
#include "TomicSense.h"
#include "TomicTriggerFilter.h"

// A fourth scalar on a single held acquisition. Disjoint from all
// front-panel and disconnected-test selectors. Frequencies are whole Hz.
static inline uint32_t pxieLiveClockKey(uint32_t source,uint32_t hz) {
    if (source==2 && hz==10000000u) return 0xd00a0000u;
    if (source==3 && hz>=1250000000u && hz<=2500000000u)
        return 0x80000000u+(hz-1250000000u);
    return UINT32_MAX;
}
static inline uint32_t pxieLiveClockSource(uint32_t key) {
    if (key==0xd00a0000u) return 2;
    return key>=0x80000000u && key<=0x80000000u+1250000000u ? 3:0;
}
static inline uint32_t pxieLiveClockHz(uint32_t key) {
    const uint32_t source=pxieLiveClockSource(key);
    return source==3 ? 1250000000u+(key-0x80000000u):source==2 ? 10000000u:0;
}

// Versioned, semantic options. Only the signed host supplies this extra
// scalar. Zero always means the original local, unfiltered receiver.
// No pin is driven by a default or by decoding an input name.
enum {
    PXIeFrontLocal=0, PXIeFrontTRIG=1, PXIeFrontPFI0=2, PXIeFrontPFI1=3, PXIeFrontPFI0Fine=4,
    PXIeFrontBackplane=5,
    PXIeFrontOff=0, PXIeFrontAdvanceReady=1, PXIeFrontStartReady=2,
    PXIeFrontStarted=3, PXIeFrontDone=4, PXIeFrontEndRecord=5,
    PXIeFrontArmReady=6, PXIeFrontReferenceReady=7,
    PXIeFrontRunning=8, PXIeFrontActive=9, PXIeFrontReference=10
};

static inline uint32_t pxieLiveIOKey(uint32_t source, uint32_t filter, uint32_t pin,
                                    uint32_t event, uint32_t clockOut) {
    // Keep the v15 wire form intact for existing recordings. Bit 12
    // selects the PFI 0 TDC route, bit 13 extends the event index.
    const uint32_t fine=source==PXIeFrontPFI0Fine;
    const uint32_t port=fine ? (uint32_t)PXIeFrontPFI0:source;
    if (source>PXIeFrontPFI0Fine || filter>2 || pin>1 || event>PXIeFrontReference ||
        clockOut>1 || (pin && !event) || (event==PXIeFrontReference && port>=2 && !fine) ||
        (port>=2 && (filter || (event && pin==port-2)))) return UINT32_MAX;
    const uint32_t flags=port|(filter<<2)|(pin<<4)|((event&7u)<<5)|(clockOut<<8)|
                         (fine<<12)|((event>>3)<<13);
    return flags ? 0x51600000u|flags : 0;
}

// Bits 14..15 bind the normal 1 Vpp high-impedance receiver to the
// previously prepared input filters. They are not commands to change
// impedance, coupling or bandwidth on a connected instrument.
static inline uint32_t pxieLiveIOBand(uint32_t code) {
    const uint32_t tag=(code>>14)&3;
    return tag==0 ? 20u:tag==1 ? 175u:tag==2 ? 300u:0u;
}
static inline uint32_t pxieLiveIOPreset(uint32_t code) {
    return pxieTomicLivePreset(1000,pxieLiveIOBand(code));
}
static inline uint32_t pxieLiveIOWithBand(uint32_t base,uint32_t mhz) {
    const uint32_t preset=pxieTomicLivePreset(1000,mhz);
    if (!preset || (base && (base&0xffffce00u)!=0x51600000u)) return UINT32_MAX;
    return mhz==20 ? base:0x51600000u|base|(preset&0xc000u);
}

// A held record or a bounded DMA ring with all four cores on one input. This
// names an input, never a converter mode. Bits 14 and 15 are the filter of
// the prepared high impedance front, as above. The key is disjoint from
// every clock, panel, bus and rate code. pxieLiveOneInput() is one-based.
enum { PXIeLiveOneProtocol=1, PXIeOneStepProtocol=2, PXIeOneRecordProtocol=1, PXIeLiveOneTag=0x4f4e4531 };
static inline uint32_t pxieLiveOneKey(uint32_t input,uint32_t mhz) {
    const uint32_t preset=pxieTomicLivePreset(1000,mhz);
    return input<2 && preset ? 0xd0050000u|(preset&0xc000u)|input : UINT32_MAX;
}
static inline uint32_t pxieLiveOneInput(uint32_t key) {
    return key!=UINT32_MAX && key==pxieLiveOneKey(key&1u,pxieLiveIOBand(key)) ? 1u+(key&1u) : 0u;
}
static inline uint32_t pxieLiveOneMode(uint32_t key) {
    const uint32_t input=pxieLiveOneInput(key);
    return input==1 ? 8u : input==2 ? 10u : 0u;
}
// The comparator, filter and pins are those of the same local acquisition.
static inline uint32_t pxieLiveOneFront(uint32_t key) {
    return pxieLiveOneInput(key) ? pxieLiveIOWithBand(0,pxieLiveIOBand(key)) : UINT32_MAX;
}

// The chassis route is a separate protocol. No combination of pin,
// event, clock output or diagnostic DAC flags can request a bus driver.
// Source selects a local comparator or the dedicated TRIG input. The
// listener is always a rising PXI_Trig0 reference without a local TDC.
enum { PXIeLiveBusSource=1, PXIeLiveBusListener=2, PXIeLiveBusProtocol=2,
       PXIePassiveBusProtocol=1 };
// Only the follower has an adjustable sampling phase. 1 = factory zero,
// 2 = +100 ps pilot, 3 = measured correction, 4 = lock check, 5 = home.
// 6 = one small feedback step after measuring the corrected receiver.
// The local acquisition ordinal occupies the entire upper word.
static inline uint64_t pxieLivePhaseToken(uint32_t ordinal,uint32_t role,uint32_t step,int32_t fs) {
    if (!ordinal || (role!=1 && role!=2) || !step || step>6 || fs<-200000 || fs>200000 ||
        (role==1 || step==1 || step==4 || step==5 ? fs!=0:step==2 ? fs!=100000:
         step==6 && (!fs || fs < -16000 || fs>16000))) return 0;
    return ((uint64_t)ordinal<<32)|0xc7000000u|(role<<22)|(step<<19)|(uint32_t)(200000+fs);
}
// Deliberately disjoint from ordinary shared Live. A bit-8 change on an
// existing TX or RX must still be rejected. Only a prepared phase run
// can name this fixed 20 MHz, CH 0 rising, 150 mV source.
enum { PXIeLivePilotRoute=0x53ad0100u, PXIeLivePilotProtocol=1 };
// A weak common reference need not cross a comparator threshold.
// The only permitted trigger is a CH 1 falling step on the open input.
// CH 0 carries the reference. Bits 14 and 15 name its existing filter.
enum { PXIeLiveStepPilotProtocol=1 };
static inline uint32_t pxieLiveStepPilotKey(uint32_t mhz) {
    const uint32_t preset=pxieTomicLivePreset(1000,mhz);
    return preset ? 0x53b50000u|(preset&0xc000u):UINT32_MAX;
}
static inline int pxieLiveStepPilot(uint32_t code) {
    return code!=UINT32_MAX && code==pxieLiveStepPilotKey(pxieLiveIOBand(code));
}
static inline uint32_t pxieLiveBusRole(uint32_t code) {
    return code==PXIeLivePilotRoute || pxieLiveStepPilot(code) || code>>16==0x53ac ? 1u:code>>16==0x53ca ? 2u:0u;
}
static inline uint32_t pxieLiveBusKey(uint32_t role,uint32_t source,uint32_t filter,uint32_t mhz) {
    const uint32_t preset=pxieTomicLivePreset(1000,mhz);
    if (!preset || source>1 || filter>2 || (role!=1 && role!=2) ||
        (role==2 && (source || filter))) return UINT32_MAX;
    return (role==1 ? 0x53ac0000u:0x53ca0000u)|(preset&0xc000u)|source|(filter<<2);
}

// A paired TDC measurement preserves the already prepared 1 Vpp,
// high impedance preset. Reject all pin, event and filter modifiers.
static inline int pxieInternalClockRoute(uint32_t role,uint32_t key) {
    return key!=UINT32_MAX && key==pxieLiveBusKey(role,0,0,pxieLiveIOBand(key));
}

// Disconnected diagnostic only. The opposite channel holds a known
// internal bias while the selected comparator crosses its normal step.
// 1..5 select -125, -62.5, 0, +62.5 and +125 mV at the ADC input.
static inline uint32_t pxieLiveDCKey(uint32_t slot) {
    return slot>=1 && slot<=5 ? 0x51600000u|(slot<<9):UINT32_MAX;
}

// A DC calibration code can name exactly one prepared high-Z preset.
// The only other payload is the step on the opposite ADC channel.
static inline uint32_t pxieLiveDCWithBand(uint32_t slot,uint32_t mhz) {
    return pxieLiveDCKey(slot)|pxieLiveIOWithBand(0,mhz);
}

typedef struct {
    uint32_t source, filter, pin, event, clockOut, digital, bnc;
    uint32_t mux, routeRising, low, high, bias, cap;
    uint32_t dcSlot, dcDAC;
    int32_t levelUV;
    uint32_t widthUV;
    double tripModel, resetModel;
    double dcModel;
} PXIeLiveIOPlan;

static inline int pxieLiveIOSetting(uint64_t code, uint32_t key, PXIeLiveIOPlan *result) {
    const uint32_t bus=pxieLiveBusRole((uint32_t)code);
    const uint32_t source=(code&0x1000) ? (uint32_t)PXIeFrontPFI0Fine:(uint32_t)(code&3);
    const uint32_t filter=(code>>2)&3, pin=(code>>4)&1;
    const uint32_t event=((code>>5)&7)|((code>>10)&8), clk=(code>>8)&1;
    const uint32_t dc=(code>>9)&7;
    PXIeSenseChoice setting;
    const uint32_t width=pxieInputHysteresisPercent(key);
    const int pilot=code==PXIeLivePilotRoute;
    const int step=pxieLiveStepPilot((uint32_t)code);
    if (!result || code>UINT32_MAX-1 || code!=(step ? (uint32_t)code:pilot ? (uint32_t)PXIeLivePilotRoute:bus ?
        pxieLiveBusKey(bus,source,filter,pxieLiveIOBand((uint32_t)code)):
        dc ? pxieLiveDCWithBand(dc,pxieLiveIOBand((uint32_t)code)):
        pxieLiveIOWithBand(pxieLiveIOKey(source,filter,pin,event,clk),pxieLiveIOBand((uint32_t)code))) ||
        !pxieInputLevel(key,1000,&setting) || setting.input>1 || setting.rising>1 ||
        (step && (setting.rising || setting.input!=1 || setting.levelUV!=40000 || width)) ||
        (pilot && (!setting.rising || setting.input || setting.levelUV!=150000 || width)) ||
        (bus==2 && (!setting.rising || setting.input || setting.levelUV || width)) ||
        (source && setting.input) || (source>=2 && (setting.levelUV || width)) ||
        setting.levelUV%2500 || setting.levelUV < -250000 || setting.levelUV > 250000) return 0;
    __builtin_memset(result,0,sizeof *result);
    result->source=bus==2 ? (uint32_t)PXIeFrontBackplane:source;
    result->filter=filter;
    result->pin=pin;
    result->event=event;
    result->clockOut=clk;
    result->dcSlot=dc;
    result->digital=result->source>=2;
    result->bnc=source==PXIeFrontTRIG;
    result->mux=filter==PXIeTriggerRejectHF ? 1u:filter==PXIeTriggerRejectLF ? 3u:2u;
    result->routeRising=setting.rising^(filter==PXIeTriggerRejectHF);
    const int32_t scale=result->bnc ? 10:1;
    result->levelUV=setting.levelUV*scale;
    result->widthUV=result->digital ? 0:(width ? width*10000u : 25000u)*(uint32_t)scale;
    return 1;
}

// A record-only envelope preserves the rate/position word and the low
// sixteen route bits. Decode from a closed list, never OR a mask into IO.
static inline uint32_t pxieRecordLoadRoute(uint32_t io,uint32_t mask) {
    if (!mask || mask>3) return UINT32_MAX;
    if (!io) return 0x50460000u|mask;
    const uint32_t tag=io>>16;
    const unsigned kind=tag==0x5160 ? 1:tag==0xd005 ? 2:tag==0x53ac ? 3:tag==0x53ca ? 4:0;
    return kind ? 0x50500000u+(kind<<18)+(mask<<16)+(io&65535u):UINT32_MAX;
}
static inline uint32_t pxieRecordLoadDecode(uint32_t wire,uint32_t *io) {
    if (!io) return 0;
    *io=wire;
    if ((wire&~3u)==0x50460000u && (wire&3u)) {*io=0;return wire&3u;}
    const unsigned kind=((wire>>16)-0x5050u)>>2,mask=(wire>>16)&3u;
    if (!mask || kind<1 || kind>4) return 0;
    const uint32_t tag=kind==1 ? 0x5160u:kind==2 ? 0xd005u:kind==3 ? 0x53acu:0x53cau;
    *io=(tag<<16)|(wire&65535u);
    return mask;
}

// Calibrate the comparator against this module. Slot 2 never becomes a
// sampled vector. PFI inputs have no analog level, including PFI 0 via the TDC.
static inline int pxieLiveIOPlan(const uint8_t *data, size_t length, uint32_t code,
                                 uint32_t key, PXIeLiveIOPlan *result) {
    PXIeSenseChoice s;
    PXIeLiveIOPlan io;
    if (!data || length!=0x7000 || !result || !pxieLiveIOSetting(code,key,&io) ||
        !pxieInputLevel(key,1000,&s)) return 0;
    if (io.dcSlot) {
        const uint32_t peer=1u-s.input;
        const uint32_t band=pxieLiveIOBand(code);
        const uint32_t filter=band==300 ? 0u:band;
        const double v=0.0625*(3.0-io.dcSlot);
        const PXIeTomicPlan target=pxieTomicFront(data,length,peer,1000000,0,filter,1000,v,0,0);
        const PXIeTomicPlan mid=pxieTomicFront(data,length,peer,1000000,0,filter,1000,0,0,0);
        if (target.status!=PXIeTomicOK || mid.status!=PXIeTomicOK || target.adc!=2*peer ||
            target.offsetDAC<8192 || target.offsetDAC>57344 || mid.offsetDAC<24576 || mid.offsetDAC>40960 ||
            !(target.actualRange>=0.75 && target.actualRange<=1.25) ||
            !(target.actualOffset>=v-0.001 && target.actualOffset<=v+0.001)) return 0;
        io.dcDAC=target.offsetDAC;
        io.dcModel=mid.actualOffset-target.actualOffset;
    }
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
        const uint32_t mhz=pxieLiveIOBand(code);
        const PXIeTomicInput c={(!io.bnc && ((key>>26)&(1u<<s.input))) ? 50u:1000000u,0,(io.bnc || mhz==300) ? 0u:mhz,io.bnc ? 10000u:1000u,0.0};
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
