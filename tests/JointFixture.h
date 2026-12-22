#pragma once
#include "../Shared/Headers/PXIeSupport.h"
static inline void PXIeAnnounceTest(PXIeBarrier *page,uint64_t value) {
    // Test peer mimics the DriverKit release store on private test memory.
    __atomic_store_n(&page->waiting,value,__ATOMIC_RELEASE);
}
