#pragma once
#include "../../Shared/Headers/TopazAPI.h"

// A clock source belongs to a single, scoped port. In particular it must
// not change another card's identity checks or persist into its next arm.
namespace topaz::dma {
template<class T> constexpr auto expectedClock(const T &timer,int)
    -> decltype(timer.clockControl()) {return timer.clockControl();}
template<class T> constexpr uint32_t expectedClock(const T &,...){return PXIeClockControl;}
// The converter mode has the same scope. A port without an opinion is the
// two-input build default.
template<class T> constexpr auto converterMode(const T &timer,int)
    -> decltype(timer.converterMode()) {return timer.converterMode();}
template<class T> constexpr uint32_t converterMode(const T &,...){return PXIeADCMode;}
}
