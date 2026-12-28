#pragma once
#include <stdint.h>

// Only an additional word on a fixed-input arm. Leave the analog setting
// and trigger bits in the established request word. Never accept this for
// an output step, a pilot, a relay change, a page read or a commit.
static inline uint64_t PXIeFleetJointRequest(uint32_t slots,uint32_t port,uint32_t source,uint32_t count) {
    if ((slots!=2 && slots!=4 && slots!=8 && slots!=16) || port>255 || source>255 ||
        port==4 || source==4 || count<2 || count>255) return 0;
    return (UINT64_C(0x464a)<<48)|((uint64_t)port<<40)|((uint64_t)source<<32)|((uint64_t)count<<16)|slots;
}
