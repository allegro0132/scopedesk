#pragma once
#include "JointFixture.h"
static inline void FixtureRingPublish(PXIeRingHeader *h, uint32_t n) {
    __atomic_store_n(&h->published,n,__ATOMIC_RELEASE);
}
static inline void FixtureRingState(PXIeRingHeader *h, uint32_t state) {
    __atomic_store_n(&h->state,state,__ATOMIC_RELEASE);
}
static inline void FixtureDuoOffer(PXIeRingHeader *h, uint32_t n) {
    __atomic_store_n(&h->offered,n,__ATOMIC_RELEASE);
}
