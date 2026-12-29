#pragma once
#include "../../Shared/Headers/TopazAPI.h"

// A clock source belongs to a single, scoped port. In particular it must
// not change another card's identity checks or persist into its next arm.
namespace topaz::dma {
template<class T> constexpr auto expectedClock(const T &timer,int)
    -> decltype(timer.clockControl()) {return timer.clockControl();}
template<class T> constexpr uint32_t expectedClock(const T &,...){return PXIeClockControl;}
}
