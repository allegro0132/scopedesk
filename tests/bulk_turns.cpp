// Independent absolute-byte oracle. No constants for physical turn indices.
#include <cassert>
#include <cstdint>
#include <cstdio>
#include "../Shared/Headers/BulkFlow.h"

static unsigned check(unsigned rate,unsigned count,bool eight=false) {
    constexpr unsigned stride=1u<<28;
    const int large=eight ? 2:rate>200 ? 1:0;
    const unsigned block=eight ? 7680*1024:large ? 1920*1024:480*1024,read=block+256;
    const unsigned divisor=rate==333 ? 30:10000/rate;
    const unsigned logical=(40000000000ull/divisor+block-1)/block;
    const unsigned cap=uint64_t(rate==500 ? 4240000:4480000)*10000/divisor;
    assert(PXIeTurnCursorLimit(count)==cap);
    assert(PXIeTurnDeadline(count)==(rate==500 ? 4240000:4480000));
    unsigned i=0,prev=0,kept=0,laps=0,matches=0,invalidStops=0;
    auto frame=[&](unsigned start,unsigned pace,unsigned part,unsigned skip,unsigned n) {
        const auto p=PXIeSweepAt(i,large);
        assert(p.start==start && p.pace==pace && p.part==part && p.seek==start%stride);
        assert(!(p.seek&255) && p.seek<=stride-read && p.skip==skip && p.keep==n);
        assert(!n || p.start+p.skip==kept);
        kept+=n;
        const unsigned common=i ? prev+read-start:0;
        assert(common<=read && p.overlap==common);
        if (common) ++matches;
        prev=start;
        const unsigned ready=pace+read+64+PXIeStreamGuard;
        unsigned last=start+stride-PXIeStreamGuard;
        if (last>cap) last=cap;
        assert(ready<last && p.ready==ready && !PXIeTurnWithin(i,ready-1,count));
        assert(PXIeTurnWithin(i,ready,count) && PXIeTurnWithin(i,last-1,count));
        assert(!PXIeTurnWithin(i,last,count) && !PXIeTurnWithin(i,UINT32_MAX,count));
        assert(!PXIeTurnWithin(i,ready,count+1));
        ++i;
        if (part<3) {
            ++invalidStops;
            assert(!PXIeSweepComplete(i,large) && !PXIeSweepLogical(i,large) && !PXIeSweepMatches(i,large));
        }
    };
    for (unsigned l=0;l<logical;++l) {
        const unsigned start=l*block;
        assert(PXIeSweepPrefix(l,large)==i);
        if (start%stride+read>stride) {
            const unsigned edge=(start/stride+1)*stride,tail=edge-start;
            assert(tail<block);
            frame(edge-read,edge,0,0,0);
            frame(edge-read,edge,1,read-tail,tail);
            frame(edge,edge,2,0,0);
            frame(edge,edge,3,0,block-tail);
            ++laps;
        } else frame(start,start,4,0,block);
        assert(PXIeSweepComplete(i,large) && PXIeSweepLogical(i,large)==l+1);
        assert(PXIeSweepLaps(i,large)==laps && PXIeSweepMatches(i,large)==matches);
        assert(kept==(l+1)*block);
    }
    assert(PXIeSweepPrefix(logical,large)==count && i==count && invalidStops==laps*3);
    assert(!PXIeTurnWithin(count,PXIeSweepAt(count-1,large).ready,count));
    const auto method=PXIeTurnForLimit(count);
    const auto low=kept+64+256+PXIeStreamGuard, high=(cap+63)&~63u;
    assert(!(low&63) && !(high&63));
    for (unsigned m=PXIeRingFour;m<=PXIeRingLast;++m) {
        // New sizes share the clock but have their own lower bound.
        const bool same=(rate==200 && (m==PXIeRingTurn200 || m==PXIeRingEight200)) ||
            (rate==400 && (m==PXIeRingLarge400 || m==PXIeRingEight400)) ||
            (rate==500 && (m==PXIeRingLarge500 || m==PXIeRingEight500));
        assert(PXIeTurnTerminal(m,low)==(m==method || (same && eight)));
        assert(PXIeTurnTerminal(m,high-64)==(m==method || same));
        assert(PXIeTurnTerminal(m,low-64)==(same && m!=method && eight));
        assert(!PXIeTurnTerminal(m,high));
        assert(!PXIeTurnTerminal(m,low+1) && !PXIeTurnTerminal(m,low%stride));
    }
    std::printf("%u MB/s %u reads %u turns %u retained bytes, %u partial stops refused\n",
        rate,count,laps,kept,invalidStops);
    return i;
}

int main() {
    unsigned all=check(80,655)+check(100,817)+check(125,1021)+check(200,1634);
    assert(all==4127);
    assert(check(250,518)+check(333,691)+check(400,829)+check(500,1039)==3077);
    assert(check(200,108,true)+check(400,219,true)+check(500,276,true)==603);
    for (int k=-1;k<=3;++k) if (k<0 || k>=2) {
        assert(PXIeSweepPrefix(256,k)==UINT32_MAX && PXIeSweepAt(276,k).seek==UINT32_MAX);
        assert(!PXIeSweepComplete(277,k) && !PXIeSweepMatches(277,k));
    }
    assert(!PXIeSweepComplete(0,1) && !PXIeSweepComplete(UINT32_MAX,1) &&
           PXIeSweepPrefix(1019,1)==UINT32_MAX && PXIeSweepAt(1039,1).seek==UINT32_MAX &&
           PXIeSweepAt(UINT32_MAX,1).start==UINT32_MAX);
    assert(!PXIeTurnComplete(0) && !PXIeTurnComplete(UINT32_MAX) &&
           PXIeTurnPrefix(1629)==UINT32_MAX && PXIeTurnAt(1634).seek==UINT32_MAX &&
           PXIeTurnAt(UINT32_MAX).start==UINT32_MAX);
}
