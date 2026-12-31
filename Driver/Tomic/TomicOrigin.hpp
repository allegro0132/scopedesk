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
    // Only with quarter 4. A preset never has two spellings.
    unsigned permille=0;
    constexpr bool position() const {
        return quarter==PXIeFreePosition ? permille<=1000 && (permille%250 || !permille || permille==1000):
            quarter>=1 && quarter<=3 && !permille;
    }
    constexpr bool allowedRate() const {
        return pxieTriggerDivider(divider);
    }
    constexpr bool enabled() const { return tiles || quarter || permille; }
    constexpr bool valid() const {
        if (resident) return tiles==4 && position() && allowedRate() &&
            residentGroups>=PXIeDeepMinGroups && residentGroups<=PXIeDeepGroups &&
            !(residentGroups&(residentGroups-1));
        return !enabled() ? divider==1 : allowedRate() && ((tiles==1 || tiles==4 || tiles==16) && position());
    }
    constexpr bool supports(unsigned slots) const {
        return valid() && (slots==1 || (slots==2 && enabled() && !resident));
    }
    constexpr unsigned groups() const {return tiles*PXIeLiveRefTile;}
    constexpr unsigned transfer() const {
        return tiles==1 ? PXIeStreamWindowBytes/8 : groups()+PXIeStreamOverlap/8;
    }
    constexpr unsigned perMille() const {return quarter==PXIeFreePosition ? permille:quarter*250;}
    constexpr unsigned visibleBefore() const {return pxieLivePretrigger(groups(),perMille(),false);}
    // Groups of the stopped ring in front of the reference.
    constexpr unsigned residentBefore() const {return pxieLivePretrigger(residentGroups,perMille(),true);}
    // First group of the independent second read, relative to the aligned
    // frame. At 4k it covers the whole return. The longer frames keep it
    // around the reference, and inside the frame near both ends.
    constexpr unsigned witness() const {
        if (tiles==1) return 0;
        const unsigned at=visibleBefore()/16*16,half=PXIeRecordPoints/2,last=transfer()-PXIeWaveBytes/8;
        return at<half ? 0:at-half<last ? at-half:last;
    }
    constexpr unsigned before() const {return resident ? 0:transfer()+visibleBefore();}
    constexpr unsigned after() const {return 2*transfer()-visibleBefore();}
    // Eight groups per 6.4 ns tick before division. The largest slow deep
    // record needs up to 8.39e10 ticks on one side, more than 32 bits.
    constexpr uint64_t lead() const {return uint64_t((resident ? residentBefore():before())/8)*divider;}
    constexpr uint64_t trail() const {
        return resident ? uint64_t((residentGroups-residentBefore())/8)*divider:uint64_t(after()/8+8)*divider+1;
    }
    // A divided deep record listens for the whole trigger window once its
    // pretrigger part is full. At full rate the window keeps its original
    // definition, so existing requests and records are unchanged.
    constexpr bool paced() const {return resident && divider>1;}
    static constexpr unsigned micros(uint64_t ticks) {return unsigned((ticks*4+624)/625);}
    constexpr unsigned fillUS() const {return micros(lead());}
    constexpr unsigned tailUS() const {return micros(trail());}
    // The board and the Mac use separate clocks. 1/1024 is about ten times
    // the largest expected difference.
    constexpr unsigned driftUS() const {return paced() ? tailUS()/1024+1:0;}
    // Longest time from START to REF.
    constexpr unsigned windowUS() const {return paced() ? fillUS()+PXIeLiveRefHoldUS:unsigned(PXIeLiveRefHoldUS);}
    constexpr bool operator==(LiveDepth other) const {
        return tiles==other.tiles && quarter==other.quarter && divider==other.divider && resident==other.resident && residentGroups==other.residentGroups &&
            permille==other.permille;
    }
};
static_assert(LiveDepth{1,1}.lead()==548 && LiveDepth{1,3}.trail()==785 &&
              LiveDepth{4,2}.lead()==1540 && LiveDepth{4,2}.trail()==1553 &&
              LiveDepth{16,3}.lead()==7172 && LiveDepth{16,1}.trail()==7185);
// A free position moves whole ticks. The lead and the trail share one sum.
static_assert(LiveDepth{4,4,1,false,PXIeDeepGroups,0}.lead()==1028 && LiveDepth{4,4,1,false,PXIeDeepGroups,0}.trail()==2065 &&
              LiveDepth{4,4,1,false,PXIeDeepGroups,1000}.lead()==2051 && LiveDepth{4,4,1,false,PXIeDeepGroups,1000}.trail()==1042 &&
              LiveDepth{16,4,1,false,PXIeDeepGroups,333}.visibleBefore()==1364*8 &&
              !LiveDepth{4,4,1,false,PXIeDeepGroups,500}.valid() && !LiveDepth{4,2,1,false,PXIeDeepGroups,333}.valid());
static_assert(LiveDepth{16,4,1,false,PXIeDeepGroups,1000}.witness()==PXIeLiveRefLongBytes/8-PXIeWaveBytes/8 &&
              LiveDepth{16,4,1,false,PXIeDeepGroups,1}.witness()==0 && LiveDepth{16,2}.witness()==16384-1024);
static_assert(LiveDepth{4,4,1,true,PXIeDeepMinGroups,0}.lead()==PXIeDeepEdgeTicks &&
              LiveDepth{4,4,1,true,PXIeDeepMinGroups,1000}.trail()==PXIeDeepEdgeTicks);
static_assert(LiveDepth{4,2,2500,true}.lead()==41943040000ull && LiveDepth{4,2,2500,true}.tailUS()==268435456u &&
              LiveDepth{4,2,1,true}.lead()==PXIeDeepHalfTicks && LiveDepth{4,2,1,true}.windowUS()==PXIeLiveRefHoldUS);
}
