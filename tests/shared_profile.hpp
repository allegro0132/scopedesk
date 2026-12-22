#pragma once

#ifndef PXIE_SHARED_SECONDS
#define PXIE_SHARED_SECONDS 20
#endif
namespace coupled {
constexpr unsigned seconds=PXIE_SHARED_SECONDS;
static_assert(seconds==20 || seconds==150 || seconds==900);
constexpr bool flow=seconds==900;
constexpr unsigned pulse=flow ? PXIeRingDuoStart900:seconds==20 ? PXIeRingDuoStartTwenty:PXIeRingDuoStart150;
constexpr unsigned gate=flow ? PXIeRingDuoGate900:seconds==20 ? PXIeRingDuoGateTwenty:PXIeRingDuoGate150;
constexpr unsigned count=flow ? PXIeLongFlowLimit:seconds==20 ? PXIeRingFourCount:PXIeRingMaxCount;
constexpr unsigned stamp=flow ? 0x02000000:seconds==20 ? 0:0x01000000;
// Long-duration simulations run the complete C++ producer on both
// sides, but normally keep only a bounded prefix on disk for replay.
#ifdef PXIE_SHARED_SAVE_COUNT
constexpr unsigned save=PXIE_SHARED_SAVE_COUNT;
#else
constexpr unsigned save=seconds==20 ? 0u:65u;
#endif
static_assert(save<count);
inline unsigned pace(unsigned n) {
    return (flow ? PXIeFlowPace(n):n*PXIeStreamBlockBytes)/8u;
}
struct Slot {
    uint64_t last=0;
    bool due(uint64_t now,uint64_t start,unsigned turn,bool sender) {
        const auto target=start+(1152+3840+pace(turn-2))*5+(sender?0:1200);
        if (now<target || now<last+2400) return false;
        last=now;
        return true;
    }
};
}
