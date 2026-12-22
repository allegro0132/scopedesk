#pragma once
#include "analog_bus.hpp"

// Here both channels may come from a saved numeric image. Derive each
// virtual grounded ADC from the *issued* offset and its own EEPROM row.
// The sweep still has to pass all ordinary response, drift and rail checks.
struct RangeBus:AnalogBus {
    const AnalogCal &cal;
    PXIeTomicKeys row[2]{};
    RangeBus(const AnalogCal &cal,PXIeTomicPreset a,PXIeTomicPreset b):cal(cal) {
        spanMV=a.rangeMV;span1MV=b.rangeMV;
        bandMHz=a.bandMHz;band1MHz=b.bandMHz;
        assert(pxieTomicKeys(0,1000000,0,a.filterMHz,spanMV,1,&row[0])==PXIeTomicOK);
        assert(pxieTomicKeys(1,1000000,0,b.filterMHz,span1MV,1,&row[1])==PXIeTomicOK);
    }
    void MemoryRead32(unsigned bar,unsigned addr,uint32_t *v) {
        AnalogBus::MemoryRead32(bar,addr,v);
        if (addr!=0x20170 || dropped) return;
        const unsigned lane=(slot-1)%4,channel=lane/2;
        const auto &k=row[channel];
        const auto mid=pxieTomicU32(cal.image,k.mid);
        const double baseline=pxieTomicF32(cal.image,k.zero);
        const double gain=pxieTomicF32(cal.image,k.slope);
        const double range=pxieTomicF32(cal.image,k.range);
        assert(gain>0 && range>0);
        const double volts=(double(codes[channel])-mid)/gain-baseline;
        const double q=volts*1024/range;
        assert(q>=-510 && q<=510);
        *v=unsigned(int(q+(q>=0 ? 0.5:-0.5))+int(lane%2))&1023;
    }
};
