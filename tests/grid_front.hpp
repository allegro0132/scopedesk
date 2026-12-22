#pragma once
#include "band_fixture.hpp"

// Model just the FIFO's signed response to the three planned DAC codes.
// This exercises the real serial command count, including optional VCAP
// commands and zero-correction presets, without borrowing a different
// table's qualification receipt.
struct TableBus: AnalogBus {
    analog::Profile plan;
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        const unsigned lane=slot%4;
        AnalogBus::MemoryRead32(b,a,v);
        if (a!=0x20170) return;
        int code=int(lane)-3;
        for (unsigned i=0;i<2;++i) {
            const unsigned step=phase==2+i*3 ? analog::up : phase==3+i*3 ? analog::down:analog::center;
            assert(codes[i]==plan.bias[i][step] && cap[i]==plan.cap[i]);
            if (patterns[i]&(1u<<lane)) code+=step==analog::up ? 128 : step==analog::down ? -128:0;
        }
        *v=unsigned(code)&1023;
    }
};
