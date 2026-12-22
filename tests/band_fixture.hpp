#pragma once
#include "edge_bus.hpp"

static inline void resealModel(AnalogCal &cal) {
    for (auto area:topaz::calibration::sections) {
        uint16_t sum=0;
        for (auto i=area.begin;i<area.end;++i) sum+=cal.image[i];
        cal.image[area.checksum]=uint8_t(sum);
        cal.image[area.checksum+1]=uint8_t(sum>>8);
    }
    cal.uniform=cal.matched=0;
    cal.check();
    assert(cal.ok());
}

// The three bandwidths deliberately have different zero codes and gains.
// Keep the 20 MHz rows unchanged for the previous replay fixtures.
// The 50 Ω paths have separate AC, DC and wideband cells. Keep
// their slopes and range multipliers different from the 1 MΩ rows.
static inline AnalogCal terminatedBands(AnalogCal cal) {
    const auto put=[&](uint32_t offset,auto v) {
        static_assert(sizeof(v)==4);
        std::memcpy(cal.image+offset,&v,4);
    };
    for (unsigned i:{0u,1u}) for (unsigned ac:{0u,1u})
        for (unsigned filter:{0u,20u,175u}) for (unsigned span:{50u,100u,200u,500u,1000u,2000u,5000u}) {
            PXIeTomicKeys k{};
            assert(pxieTomicKeys(i,50,ac,filter,span,1,&k)==PXIeTomicOK);
            put(k.slope,(span<2000 ? 48111.f:9688.f)+i*10.f);
            put(k.mid,32173u+193*i+filter+349*ac);
            put(k.range,float(span/1000.)*(ac ? 1.332f:1.201f)+(filter?0.f:float(span)*0.000001f));
            put(k.zero,float(span/1000.)*(ac ? 0.00007f:-0.00038f));
        }
    resealModel(cal);
    return cal;
}

static inline AnalogCal withBands(AnalogCal cal) {
    auto put=[&](unsigned pos,auto value) {
        static_assert(sizeof(value)==4);
        std::memcpy(cal.image+pos,&value,4);
    };
    for (unsigned i:{0u,1u}) for (unsigned range:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u}) {
        for (unsigned f:{0u,175u}) {
            PXIeTomicKeys k{};
            assert(pxieTomicKeys(i,1000000,0,f,range,1,&k)==PXIeTomicOK);
            put(k.mid,(f?32590u:32933u)+i*45);
            put(k.range,float(range/1000.)*(f?0.984375f:1.0625f));
            put(k.zero,float(range/1000.)*(f ? -0.00011f:0.00019f));
        }
    }
    resealModel(cal);
    return cal;
}
