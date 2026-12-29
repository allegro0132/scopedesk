#pragma once
#include <stdint.h>

// A separate CPU-only page. The host can only shorten an existing arm.
// The read-only event page and all DMA pages are independent of this word.
typedef struct { uint32_t stop; } PXIeLiveRefControl;
static inline void PXIeLiveRefCancel(PXIeLiveRefControl *c) {
    __atomic_store_n(&c->stop,1u,__ATOMIC_RELEASE);
}
static inline int PXIeLiveRefCancelled(const PXIeLiveRefControl *c) {
    return __atomic_load_n(&c->stop,__ATOMIC_ACQUIRE)!=0;
}

static inline uint64_t PXIeLiveRefHold(uint32_t ordinal,uint32_t key,uint32_t tiles) {
    if (!ordinal || ordinal==UINT32_MAX || !key || key>65535 || (tiles!=1 && tiles!=4 && tiles!=16)) return 0;
    return ((uint64_t)(0x5460u|tiles)<<48)|((uint64_t)ordinal<<16)|key;
}

// A bounded group count (in 2048-group units), next ordinal and calibrated
// comparator selection. The diagnostic has a disjoint marker and selector.
static inline uint64_t PXIeLiveRefRequest(uint32_t ordinal,uint32_t key,uint32_t tiles,int diagnostic) {
    if (!ordinal || ordinal==UINT32_MAX || !key || key>65535 ||
        (tiles!=1 && tiles!=4 && tiles!=16) || (diagnostic!=0 && diagnostic!=1)) return 0;
    return ((uint64_t)((diagnostic?0x5360u:0x5260u)|tiles)<<48)|((uint64_t)ordinal<<16)|key;
}

// Only an additional word on a fixed-input arm. Leave the analog setting
// and trigger bits in the established request word. Never accept this for
// an output step, a pilot, a relay change, a page read or a commit.
static inline uint64_t PXIeFleetJointRequest(uint32_t slots,uint32_t port,uint32_t source,uint32_t count) {
    if ((slots!=2 && slots!=4 && slots!=8 && slots!=16) || port>255 || source>255 ||
        port==4 || source==4 || count<2 || count>255) return 0;
    return (UINT64_C(0x464a)<<48)|((uint64_t)port<<40)|((uint64_t)source<<32)|((uint64_t)count<<16)|slots;
}
