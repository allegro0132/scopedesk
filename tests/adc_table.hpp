#pragma once
#include "analog_bus.hpp"

// A single synthetic calibration image for both diagnostics.
namespace adc_fixture {
inline AnalogCal fixture(unsigned base=480) {
    auto cal=tableFixture();
    for (unsigned k=0;k<3;++k) for (unsigned i=0;i<4;++i) {
        uint32_t code=base+20*k+i;
        std::memcpy(&cal.image[18048+96*k+4*i],&code,4);
    }
    const auto &s=topaz::calibration::sections[5];
    uint16_t sum=0;
    for (unsigned i=s.begin;i<s.end;++i) sum+=cal.image[i];
    cal.expected[5]=cal.actual[5]=sum;
    return cal;
}

inline void toneSum(AnalogCal &cal) {
    for (auto section:{3u,5u}) {
        const auto &a=topaz::calibration::sections[section];
        uint16_t s=0;
        for (unsigned j=a.begin;j<a.end;++j) s+=cal.image[j];
        cal.actual[section]=cal.expected[section]=s;
    }
}
inline AnalogCal withInternalTone(AnalogCal t) {
    auto word=[&](unsigned off,auto x) {
        static_assert(sizeof(x)==4);
        std::memcpy(&t.image[off],&x,4);
    };
    for (unsigned i=0;i<2;++i) {
        const unsigned at=4*((26+3*i)*16+4);
        word(388+4*(38*i+4),48000.f-200*i);
        word(8256+at,32780u+i*13);
        word(10176+at,.765625f+.001953125f*i);
        word(12096+at,.00048828125f);
        word(700+12*i,2562u+i*8);
    }
    toneSum(t);
    return t;
}
} // namespace adc_fixture
