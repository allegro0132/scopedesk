#include "../Driver/Trigger/CrossIndex.hpp"
#include <cassert>
#include <cstdio>
using namespace topaz::cross;

static constexpr uint64_t tag(unsigned t,uint64_t v) { return (uint64_t(t)<<61)|v; }
static constexpr uint64_t top=(uint64_t(1)<<61)-1;
int main() {
    // Two references measured separately on A, v50.
    uint64_t first[]={tag(2,4778490726),tag(3,4778587015),tag(7,4778587015),tag(4,907)};
    uint64_t second[]={tag(2,4778604298),tag(3,4778772746),tag(7,4778772746),tag(4,1484)};
    Window w;
    assert((w.parse<125,262144>(first) && w.first==5138 && w.seek==41088));
    assert((w.parse<125,262144>(second,w.reference) && w.first==9756 && w.seek==77952));
    uint64_t v[]={tag(2,1),tag(3,160001),tag(7,160001),tag(4,260),
                  tag(2,190000),tag(3,2000000),tag(7,2000000),tag(4,1600)};
    Index i;
    auto legacy=[&](const uint64_t *p,unsigned n){return i.parse<1250,16777216>(p,n);};
    assert(legacy(v,8) && i.slots[0].seek==0 && i.slots[1].first==10560 && i.slots[1].seek==84480);
    assert(!legacy(nullptr,8) && !legacy(v,9) && !legacy(v,7));
    for(unsigned j=0;j<8;++j) {
        uint64_t tmp=v[j];
        v[j]=tmp&~top;
        assert(!legacy(v,8));
        v[j]=tmp|top;
        assert(!legacy(v,8));
        for (unsigned k=61;k<64;++k) {
            v[j]=tmp^(uint64_t(1)<<k);
            assert(!legacy(v,8));
        }
        v[j]=tmp;
    }
    v[4]=tag(2,160001); assert(!legacy(v,8)); v[4]=tag(2,190000);
    v[3]=tag(4,259); assert(!legacy(v,8)); v[3]=tag(4,260);
    v[1]=tag(3,160000); v[2]=tag(7,160000); assert(!legacy(v,8));
    for(unsigned k=160000;k<=34000000;k+=17) {
        v[0]=tag(2,top-k); v[1]=tag(3,top); v[2]=tag(7,top);
        const unsigned group=k*8u/1250-1024;
        const unsigned blocks=group/16*2+260;
        v[3]=tag(4,blocks);
        assert((w.parse<1250,16777216>(v)) && w.first==group && w.seek==group/16*128);
        v[3]=tag(4,blocks-1); assert(!(w.parse<1250,16777216>(v)));
    }
    // The real 256 MiB slot supplies 21 address bits in units of 128.
    // Exercise every counter value, including the last possible read.
    for (uint64_t ticks=159999;ticks<=4194305;++ticks) {
        const uint64_t group=ticks*8-1024;
        const uint64_t aligned=group/16*128;
        const uint64_t blocks=(aligned+16640)/64;
        const uint64_t data[]={tag(2,top-ticks),tag(3,top),tag(7,top),tag(4,blocks)};
        const bool ok=ticks>=160000 && blocks<=4194304;
        assert(w.parse(data)==ok);
        if (ok) assert(w.first==group && w.seek==aligned);
    }
    uint64_t full[]={tag(2,100000),tag(3,1600000),tag(7,1600000),tag(4,1670001),
                     tag(2,1793599),tag(3,3193600),tag(7,3193600),tag(4,1570002)};
    assert(i.parse(full,8) && i.slots[0].seek==95991808 && i.slots[1].seek==89591808);
    assert(!legacy(full,8) && !i.parse(v,8));
    full[3]=tag(4,4194305); assert(!i.parse(full,8));
    puts("Cross seek: prior dividers and full-rate 256 MiB slots, all counter positions passed");
}
