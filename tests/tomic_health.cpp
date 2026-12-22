#include "../Shared/Headers/TomicHealth.h"
#include <cassert>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <limits>
#include <initializer_list>

static uint8_t data[0x7000];
static void put(unsigned pos, uint32_t n) { std::memcpy(data+pos,&n,4); }
static void value(unsigned pos, float n) { std::memcpy(data+pos,&n,4); }

static unsigned check(unsigned z=1000000,unsigned ac=0,unsigned edge=0) {
    return pxieTomicHealth(data,sizeof data,0,z,ac,0,1000,edge);
}

static void health() {
    assert(pxieTomicHealth(nullptr,sizeof data,0,1000000,0,0,1000,1)==PXIeHealthSelection);
    assert(pxieTomicHealth(data,sizeof data-1,0,50,1,0,1000,1)==PXIeHealthSelection);
    assert(check(1000000,2)==PXIeHealthSelection && check(50,0,2)==PXIeHealthSelection);
    PXIeTomicKeys k{};
    assert(pxieTomicKeys(0,1000000,0,0,1000,0,&k)==PXIeTomicOK);
    put(8040,200);
    put(8044,60);
    value(k.slope,12000);
    put(k.mid,32768);
    value(k.range,1);
    value(k.zero,.1f);
    for (unsigned x:{k.lowMid,k.highMid}) put(x,2048);
    for (unsigned x:{k.lowSlope,k.highSlope}) value(x,2000);
    assert(!check() && !check(1000000,1));
    auto changed=[](unsigned index,float replacement, unsigned expected) {
        const float saved=float(pxieTomicF32(data,index));
        value(index,replacement);
        if (check()!=expected)
            std::fprintf(stderr,"key %u value %g expected %x found %x\n", index, replacement, expected, check());
        assert(check()==expected);
        value(index,saved);
    };
    changed(k.range,1.5f,0);
    changed(k.range,std::nextafter(1.5f,2.f),PXIeHealthRange|PXIeHealthFrontGuard);
    // Both the span and residual were rounded. One upward step in
    // the stored residual still overlaps the 10% interval at this scale.
    const auto up=std::nextafter(.1f,1.f);
    changed(k.zero,up,0);
    changed(k.zero,std::nextafter(up,1.f),PXIeHealthResidual);
    changed(k.zero,-.1f,0);
    changed(k.slope,1e6f,PXIeHealthCenter);
    changed(k.slope,-32.f,PXIeHealthFrontGuard);
    changed(k.highSlope,999,PXIeHealthHighGuard);
    changed(k.lowSlope,2641,PXIeHealthLowSlope);
    changed(k.highSlope,5001,PXIeHealthHighSlope|PXIeHealthHighGuard);
    for (float invalid:{NAN,INFINITY,-INFINITY,std::numeric_limits<float>::max()}) {
        changed(k.lowSlope,invalid,PXIeHealthLowSlope|PXIeHealthLowGuard);
        changed(k.zero,invalid,PXIeHealthResidual|PXIeHealthFrontGuard);
        changed(k.range,invalid,PXIeHealthRange|PXIeHealthFrontGuard);
    }
    changed(8048,NAN,PXIeHealthDelay);
    changed(8052,NAN,0);
    put(k.lowMid,1536+69); put(k.highMid,2560+70);
    assert(!check());
    put(k.lowMid,1536+68); put(k.highMid,2560+71);
    assert(check()==(PXIeHealthLowMid|PXIeHealthHighMid));
    put(k.lowMid,2048); put(k.highMid,2048);
    put(8044,59); assert(check()==PXIeHealthEndpoints);
    put(8044,200); assert(check()==PXIeHealthTDC);
    put(8044,80); put(8040,201); assert(check()==PXIeHealthEndpoints);
    put(8040,180); put(692,65536); assert(check()==PXIeHealthCaps);
    put(692,65535); put(18244,1024); assert(check()==PXIeHealthTrim);
    put(18244,1023); put(18248,1024); assert(!check());
}

int main(int argc,char **argv) {
    if (argc==1) {
        health();
        std::puts("Tomic table health: selection, float rounding, limits, non-finite and cross-input isolation");
        return 0;
    }
    if (argc!=2 || std::strcmp(argv[1],"--table")!=0) return 1;
    while (std::fread(data,1,sizeof data,stdin)==sizeof data) {
        for (unsigned ch:{0,1}) for (unsigned z:{50,1000000}) for (unsigned ac:{0,1})
            for (unsigned band:{20,175,0}) for (unsigned mv:{50,100,200,500,1000,2000,5000,10000,20000,50000})
                for (unsigned edge:{0,1}) {
                    if (z==50 && mv>5000) continue;
                    std::printf("%u\n",pxieTomicHealth(data,sizeof data,ch,z,ac,band,mv,edge));
                }
    }
    return std::feof(stdin)?0:1;
}
