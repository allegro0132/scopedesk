#pragma once
#include "../Shared/Headers/PXIeSupport.h"

static inline void mockRollingOffer(PXIeRingHeader *p,uint32_t offer) {
    __atomic_store_n(&p->offered,offer,__ATOMIC_RELEASE);
}
static inline void mockRollingGate(PXIeBarrier *p,uint64_t ticket) {
    __atomic_store_n(&p->waiting,ticket,__ATOMIC_RELEASE);
}

static inline void mockRollingState(PXIeRingHeader *p,uint32_t state) {
    __atomic_store_n(&p->state,state,__ATOMIC_RELEASE);
}
static inline void mockRollingFrame(PXIeRingHeader *p,uint32_t count) {
    __atomic_store_n(&p->published,count,__ATOMIC_RELEASE);
}
