#pragma once

#include <cstdint>

// Software shadow values from the two export orders in trace_route_fields.
// Inject them as adversarial echoes, not as observed PCI readback values.
namespace selector_test {
constexpr uint32_t echoes[]={0x20,0x2022,0x2120,0x2020};

struct Injection {
    unsigned at=0;
    uint32_t value=0;
    unsigned reads=0;
    bool hit=false;
    void read(uint32_t *word) {
        if (at && ++reads==at) {
            *word=value;
            hit=true;
        }
    }
};
}
