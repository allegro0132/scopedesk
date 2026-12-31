#pragma once
#include "../../Shared/Headers/TopazAPI.h"
#include "../../Shared/Headers/TomicTables.h"
#include "TomicOrigin.hpp"
#include <stdint.h>

// Full-rate reference geometry. No hardware access or user-client entry.
// Logical positions remain 64-bit throughout. Only a verified read inside
// a single completed slot can be converted to a physical 128-byte seek.
namespace topaz::analog::fullRate {
constexpr unsigned slot = PXIeCrossStride, width = 8, align = 128;
constexpr unsigned pre = PXIeDepthPre, post = PXIeDepthPost;
constexpr unsigned groups = pre + post, bytes = width*groups;
constexpr unsigned count = PXIeDepthCount, step = PXIeStreamBlockBytes;
constexpr unsigned shortSize = PXIeWaveBytes, longSize = PXIeStreamWindowBytes;
constexpr unsigned tail = bytes + align - longSize;
static_assert(PXIeRecordSegments==2 && PXIeRecordPoints==2048 && PXIeCrossDivisor==1 &&
              pre==8*PXIeCrossPreTicks && post==8*(PXIeCrossPostTicks-9));
static_assert(slot==268435456 && shortSize==16640 && longSize==30976 && count==688);
static_assert(tail%align==0 && tail>(count-2)*step && tail<(count-1)*step &&
              step%align==0 && bytes+2*longSize<slot && pre%16==0);

// A transfer always uses one of two existing descriptor lengths. skip
// and keep trim the transfer in host memory; neither affects DMA credit.
struct Slice {
    uint32_t seek=0, skip=0, keep=0;
};
struct Request {
    uint64_t logical=0;
    uint32_t length=0, parts=0;
    Slice read[2]{};
    template<unsigned span=slot,bool focused=false>
    bool build(uint64_t start, unsigned size, uint64_t written) {
        static_assert(span==slot*2 || span==slot || span==slot/2 || span==slot/4 || span==slot/8);
        static_assert(!focused || span==slot*2 || span==slot);
        const bool validSize=focused ? (size==PXIeLiveRefMediumBytes || size==PXIeLiveRefLongBytes):
            (size==shortSize || size==longSize);
        if (!validSize || start%align || written%64 ||
            start>written || size>written-start || written-start>span) return false;
        Request next{};
        next.logical=start;
        next.length=size;
        const uint32_t pos=start%span, before=span-pos;
        if (size<=before) {
            next.parts=1;
            next.read[0]={pos,0,size};
        } else {
            // One read ends at the slot limit; another starts at zero.
            // Check BOTH whole reads against the retained interval, even
            // the discarded prefix/suffix. Never read another slot's data.
            const unsigned after=size-before;
            if (start<after || written-start>span-after ||
                written-start-before<size) return false;
            next.parts=2;
            next.read[0]={span-size,after,before};
            next.read[1]={0,0,after};
        }
        *this=next;
        return true;
    }
};

struct Record {
    uint64_t start=0,reference=0,tdc=0,written=0,first=0;
    record::Origin origin{};
    record::LiveDepth live{};
    uint64_t base() const { return first*width/align*align; }
    uint64_t referenceGroup() const {return first+(live.enabled()?live.before():origin.before());}
    // A short Live record is never a full Buffer page source.
    template<unsigned span=2*slot>
    bool liveWindows(Request &witness,Request &frame) const {
        if (live.resident || !live.enabled() || !live.supports(2*slot/span) || origin.code) return false;
        const uint64_t begin=base()+uint64_t(live.transfer())*width;
        // At 4k the witness covers the whole return, including an
        // off-centre REF. At 16k/64k keep it centred at the TDC position.
        const auto point=live.tiles==1 ? begin : begin+(live.visibleBefore()-PXIeRecordPoints/2)*width;
        const unsigned size=live.transfer()*width;
        if (point<begin || point+shortSize>begin+size ||
            !witness.build<span>(point,shortSize,written)) return false;
        return live.tiles==1 ? frame.build<span>(begin,size,written):
            frame.build<span,true>(begin,size,written);
    }
    uint64_t seek(unsigned i) const { return base()+(i+1==count ? tail:uint64_t(i)*step); }
    unsigned overlap(unsigned i) const {
        return i && i<count ? unsigned(seek(i-1)+longSize-seek(i)) : 0;
    }
    unsigned skip(unsigned i) const { return i ? 0 : unsigned(first*width-base()); }
    unsigned keep(unsigned i) const {
        if (i>=count) return 0;
        const auto end=i+1<count ? seek(i+1) : (first+groups)*width;
        return unsigned(end-seek(i)-skip(i));
    }
    template<unsigned span=slot>
    bool anchor(Request &out) const {
        return !live.enabled() && origin.valid() && out.build<span>(base()+uint64_t(origin.before()-PXIeRecordPoints/2)*width,shortSize,written);
    }
    template<unsigned span=slot>
    bool window(unsigned i, Request &out) const {
        return !live.enabled() && i<count && out.build<span>(seek(i),longSize,written);
    }
    template<unsigned span=slot>
    bool contained() const {
        // Include discarded prefixes and suffixes at internal wraps.
        Request r;
        if (!anchor<span>(r)) return false;
        for (unsigned i=0;i<count;++i)
            if (!window<span>(i,r)) return false;
        return true;
    }
    enum class PlanIssue : uint32_t { none,reference,tdc,bounds,origin,lead,turns,trail,center,window };
    template<unsigned span=slot,bool steps=false,bool heldReference=false>
    PlanIssue checkPlan(const uint64_t (&s)[8],uint64_t previous,PXIeTomicTDC t,record::Origin requested,unsigned inputWindow=0,
                        record::LiveDepth depth={}) {
        if (s[2]<=previous || s[3]<=s[2] || s[3]!=s[7]) return PlanIssue::reference;
        if (!s[5] || !pxieTriggeredReferenceOK(s[5],s[3],depth.divider)) return PlanIssue::tdc;
        if (t.minCode<60 || t.maxCode>200 || t.minCode>=t.maxCode) return PlanIssue::bounds;
        const uint64_t dt=s[3]-s[2];
        if (!requested.valid() || !depth.valid() || (depth.enabled() &&
            (steps || !depth.supports(2*slot/span) || requested.code || inputWindow==1))) return PlanIssue::origin;
        const auto lead=depth.enabled()?depth.lead():requested.lead();
        const auto before=depth.enabled()?depth.before():requested.before();
        const auto trail=depth.enabled()?depth.trail():requested.trail();
        if (dt<lead) return PlanIssue::lead;
        // A stepped test keeps the original 2 GiB absolute counter
        // limit. Only the final span is retained. Each physical read
        // including both wrap fragments must still fit that one slot.
        static_assert(!steps || span==slot/4 || span==slot/8);
        constexpr uint64_t limit=steps ? 64ULL*PXIeBurstMaxTicks:16ULL*span;
        // A later reference may require more than 16 complete turns
        // in the small slots. The aperture and valid overwrite checks
        // below still use one slot. Only the two fixed waits opt in.
        if (inputWindow && (steps || inputWindow>2 || PXIeStampAPI<PXIeInputWindowAPI))
            return PlanIssue::turns;
        static_assert(!heldReference || (!steps && (span==2*slot || span==slot)));
        if (heldReference && (inputWindow!=2 || requested.code || !depth.supports(2*slot/span))) return PlanIssue::origin;
        const unsigned duration=heldReference ? PXIeLiveRefHoldUS :
            inputWindow==1 ? PXIeInputMediumUS:PXIeInputLongUS;
        const uint64_t ticks=inputWindow ? uint64_t(duration)*157+512:limit/64;
        if (dt>ticks) return PlanIssue::turns;
        // START/REF use the base clock. STOP counts blocks of eight output groups.
        const auto stop=(dt+trail)/depth.divider;
        if (s[4]<stop || s[4]>stop+8) return PlanIssue::trail;
        const auto raw=uint32_t(s[5]&255);
        const auto clipped=(raw<t.minCode?t.minCode:raw>t.maxCode?t.maxCode:raw)-t.minCode;
        const auto scale=t.maxCode-t.minCode;
        const auto center=((dt*16+((s[5]>>8)&15))*scale-clipped)/(2*scale*depth.divider);
        if (center<before) return PlanIssue::center;
        Record next{s[2],s[3],s[5],s[4]*64,center-before,requested,depth};
        if (depth.resident) {
            // STOP counts all produced 64-byte ticks, even after wrap.
            // Do not pad, crop, or round away the measured TDC/STOP skew.
            const uint64_t ringBytes=uint64_t(depth.residentGroups)*8;
            if (!heldReference || span!=2*slot || next.written<ringBytes ||
                center*8<next.written-ringBytes || center*8>=next.written)
                return PlanIssue::window;
            const auto relative=center-(next.written-ringBytes)/8;
            if (relative>depth.residentGroups/2+8 || relative+65<depth.residentGroups/2)
                return PlanIssue::center;
        } else if (depth.enabled()) {
            Request witness,frame;
            if constexpr (span==2*slot || span==slot) {
                if (!next.liveWindows<span>(witness,frame)) return PlanIssue::window;
            } else return PlanIssue::window;
        } else if (!next.contained<span>()) return PlanIssue::window;
        *this=next;
        return PlanIssue::none;
    }
    template<unsigned span=slot>
    bool plan(const uint64_t (&s)[8], uint64_t previous, PXIeTomicTDC t, record::Origin requested={}) {
        return checkPlan<span>(s,previous,t,requested)==PlanIssue::none;
    }
};

struct Pair {
    Record record[2]{};
    bool parse(const uint64_t *words, unsigned size, PXIeTomicTDC t,record::Origin origin={}) {
        if (!words || size!=10) return false;
        uint64_t s[2][8]{};
        unsigned seen[8]{};
        for (unsigned i=0;i<size;++i) {
            const auto tag=words[i]>>61;
            const auto value=words[i]&((uint64_t(1)<<61)-1);
            if (!(0xbc & (1u<<tag)) || !value || seen[tag]>=2) return false;
            s[seen[tag]++][tag]=value;
        }
        Pair out{};
        if (!out.record[0].plan(s[0],0,t,origin) ||
            !out.record[1].plan(s[1],out.record[0].reference,t,origin)) return false;
        *this=out;
        return true;
    }
};
} // namespace topaz::analog::fullRate

