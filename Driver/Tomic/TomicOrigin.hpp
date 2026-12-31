#pragma once
#include "../../Shared/Headers/TopazAPI.h"

// Positions are group counts before the hardware reference, not command
// words. Only fixed-input captures accept a nonzero option.
namespace topaz::record {
// Only a full-rate fixed-input comparator can extend the interval.
// In a shared capture B verifies spacing without programming a delay.
struct Holdoff {
    unsigned code=0;
    constexpr unsigned us() const { return code && code<=4 ? 2500u<<(code-1) : 0; }
    constexpr unsigned ticks() const { return us()*625u/4u; }
    // Only an explicitly selected single-arm window extends the budget.
    // Older requests and shared receivers keep the original profiles.
    constexpr bool valid(unsigned slots,unsigned window=0) const {
        if (window>2 || (window && PXIeStampAPI<PXIeInputWindowAPI)) return false;
        if (!code) return true;
        if (code>4 || PXIeStampAPI<0x516000a2u ||
            (slots!=2 && slots!=4 && slots!=8 && slots!=16)) return false;
        const bool extended=window && PXIeStampAPI>=PXIeInputLongHoldAPI;
        if (slots==16 && !extended) return false;
        const unsigned limit=!extended ? PXIeInputDefaultUS :
            window==1 ? PXIeInputMediumUS:PXIeInputLongUS;
        const uint64_t span=PXIeCrossPreTicks+PXIeCrossPostTicks;
        return span+(slots-1)*uint64_t(ticks())<uint64_t(limit)*625/4;
    }
    constexpr bool joint() const { return valid(2) && (!code || PXIeStampAPI>=0x516000adu); }
    constexpr unsigned tag(unsigned base) const { return base|(code<<16); }
};
static_assert(Holdoff{}.ticks()==0 && Holdoff{1}.ticks()==390625 && Holdoff{4}.ticks()==3125000);
// Only paired fixed inputs may change the shared wait. Bind both
// request tags and both immutable receipts to the same preset.
constexpr bool jointWindow(unsigned window) {
    return window<=2 && (!window || PXIeStampAPI>=PXIeJointWindowAPI);
}
constexpr unsigned timedMarker(unsigned base,unsigned window) {
    return base | (window*PXIeInputWindowTag);
}
static_assert((PXIeJointWindowUnit<<8)==PXIeInputWindowTag);
struct Origin {
    unsigned code=0;
    static constexpr unsigned groups=PXIeDepthPre+PXIeDepthPost;
    constexpr bool valid() const { return code<=3 && (!code || PXIeStampAPI>=0x51600099u); }
    constexpr bool joint() const {return valid() && (!code || PXIeStampAPI>=0x516000a0u);}
    constexpr unsigned before() const { return code ? code*(groups/4) : unsigned(PXIeDepthPre); }
    constexpr unsigned lead() const { return before()/8; }
    constexpr unsigned trail() const { return (groups-before())/8+9; }
    constexpr unsigned marker(unsigned base) const { return base+(code<<8); }
    constexpr bool operator==(Origin other) const {return code==other.code;}
};
static_assert(Origin::groups==2639936 && Origin::groups%64==0 &&
              Origin{}.lead()==PXIeCrossPreTicks && Origin{}.trail()==PXIeCrossPostTicks &&
              Origin{1}.lead()==82498 && Origin{1}.trail()==247503 &&
              Origin{2}.lead()==164996 && Origin{2}.trail()==165005 &&
              Origin{3}.lead()==247494 && Origin{3}.trail()==82507);

// Full-rate single-slot Live only. Keep the entire pair of physical
// reads at a split inside this record. The wanted window begins one
// whole transfer after the nominal start, rounded down to 16 groups.
// 3 * transfer leaves room on BOTH sides, even for a one-line fragment.
struct LiveDepth {
    unsigned tiles=0,quarter=0,divider=1;
    // Deep Buffer reuses only the local REF sequencer. Its single slot
    // stores the entire stopped ring, independent of the Live tile size.
    bool resident=false;
    unsigned residentGroups=PXIeDeepGroups;
    constexpr bool allowedRate() const {
        return pxieTriggerDivider(divider);
    }
    constexpr bool enabled() const { return tiles || quarter; }
    constexpr bool valid() const {
        if (resident) return tiles==4 && quarter==2 && divider==1 &&
            residentGroups>=PXIeDeepMinGroups && residentGroups<=PXIeDeepGroups &&
            !(residentGroups&(residentGroups-1));
        return !enabled() ? divider==1 : allowedRate() && ((tiles==1 || tiles==4 || tiles==16) && quarter>=1 && quarter<=3);
    }
    constexpr bool supports(unsigned slots) const {
        return valid() && (slots==1 || (slots==2 && enabled() && !resident));
    }
    constexpr unsigned groups() const {return tiles*PXIeLiveRefTile;}
    constexpr unsigned transfer() const {
        return tiles==1 ? PXIeStreamWindowBytes/8 : groups()+PXIeStreamOverlap/8;
    }
    constexpr unsigned visibleBefore() const {return groups()*quarter/4;}
    constexpr unsigned before() const {return resident ? 0:transfer()+visibleBefore();}
    constexpr unsigned after() const {return 2*transfer()-visibleBefore();}
    constexpr unsigned lead() const {return resident ? residentGroups/16:before()/8*divider;}
    constexpr unsigned trail() const {return resident ? residentGroups/16:(after()/8+8)*divider+1;}
    constexpr bool operator==(LiveDepth other) const {
        return tiles==other.tiles && quarter==other.quarter && divider==other.divider && resident==other.resident && residentGroups==other.residentGroups;
    }
};
static_assert(LiveDepth{1,1}.lead()==548 && LiveDepth{1,3}.trail()==785 &&
              LiveDepth{4,2}.lead()==1540 && LiveDepth{4,2}.trail()==1553 &&
              LiveDepth{16,3}.lead()==7172 && LiveDepth{16,1}.trail()==7185);
}
