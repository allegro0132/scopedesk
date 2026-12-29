// Exhaust every 128-byte slot boundary, including the last short overlap.
// Compare to the original 688 physical intervals, not to a second copy
// of the grouping algorithm.
#ifdef NDEBUG
#error Segment tests require assertions
#endif
#include "../Shared/Headers/SegmentBuffer.h"
#include <cassert>
#include <cstdio>

static constexpr unsigned pages=PXIeSegmentBufferPerSlot, frames=PXIeSegmentBufferFrames;
static constexpr unsigned extent=21119616, big=491776, small=30976;
static_assert(PXIeSegmentExtent==extent && PXIeBufferWindows==43 && frames==60 && pages==45);
static void shape(unsigned group) {
    unsigned w=0,b=0,s=0,end=0,covered=0;
    for (unsigned p=0;p<pages;++p) {
        const auto page=PXIeSegmentPageAt(group,p);
        assert(page.first==w && (page.count==1 || page.count==8 || page.count==9));
        for (unsigned i=0;i<page.count;++i,++w) {
            const auto r=PXIeSegmentAt(group,w);
            assert(r.offset%128==0 && r.offset+r.length<=extent);
            if (!w) {
                assert(r.offset==10231808 && r.length==16640 && page.count==1);
                continue;
            }
            if (r.length==big) {++b;assert(page.count==1);}
            else {++s;assert(r.length==small && page.count>1);}
            if (w==1) assert(!r.offset);
            else {
                assert(r.offset+256<=end && r.offset+small>=end && end<r.offset+r.length);
                assert(r.offset>PXIeSegmentAt(group,w-1).offset);
            }
            end=r.offset+r.length;
            while (covered<688) {
                const unsigned old=covered==687 ? extent-small:covered*30720;
                assert(old>=r.offset);
                if (old+small>end) break;
                ++covered;
            }
        }
    }
    assert(b==42 && s==17 && w==frames && covered==688 && end==extent);
    assert(!PXIeSegmentAt(group,w).length && !PXIeSegmentPageAt(group,pages).count);
}

int main() {
    assert(!PXIeSegmentAt(43,0).length && !PXIeSegmentPageAt(43,0).count);
    assert(PXIeSegmentGroup(0,0)==43 && PXIeSegmentGroup(1,1u<<27)==43);
    assert(!PXIeJointBlockPageAt(43,0).count && !PXIeJointBlockPageAt(0,53).count);
    for (unsigned g=0;g<43;++g) {
        shape(g);
        unsigned n=0;
        for (unsigned i=0;i<53;++i) {
            const auto p=PXIeJointBlockPageAt(g,i);
            assert(n==p.first && p.count>=1 && p.count<=2);
            for (unsigned j=0;j<p.count;++j,++n)
                if (p.count>1) assert(PXIeSegmentAt(g,n).length==small);
        }
        assert(n==frames);
    }
    unsigned tests=0;
    for (unsigned n=2;n<=16;n*=2) {
        const unsigned span=(1u<<29)/n;
        bool seen[43]{};
        for (unsigned edge=128;edge<=extent+128;edge+=128) {
            // Include an already wrapped absolute position well above 4 GiB.
            const uint64_t base=(uint64_t(1)<<35)+span-edge;
            const unsigned g=PXIeSegmentGroup(base,span);
            assert(g<43 && g==PXIeSegmentGroup(base%span,span));
            seen[g]=true;
            unsigned splits=0;
            for (unsigned p=0;p<pages;++p) {
                const auto page=PXIeSegmentPageAt(g,p);
                unsigned count=0;
                for (unsigned i=0;i<page.count;++i) {
                    const auto r=PXIeSegmentAt(g,page.first+i);
                    if ((base+r.offset)%span+r.length>span) {
                        assert(r.length==16640 || r.length==small);
                        ++splits;
                        ++count;
                    }
                    ++count;
                }
                assert(count<=16);
            }
            assert(splits<=3);
            ++tests;
        }
        for (bool b:seen) assert(b);
    }
    std::printf("PASS %u candidate boundaries, 43 groups, 42 large and 17 short data reads, 688 old intervals per slot\n",tests);
}
