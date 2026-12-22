#include "../Shared/Headers/TomicTables.h"
#include <cassert>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <limits>
#include <iostream>
#include <iomanip>
#include <fstream>

using Plan = PXIeTomicPlan;
using Keys = PXIeTomicKeys;

static uint8_t table[0x7000];

template<class T> static void put(uint32_t index, T v) {
    static_assert(sizeof(v) == 4);
    assert(index%4 == 0 && index + 4 <= sizeof table);
    std::memcpy(table+index,&v,4);
}

static Plan test(double offset=0, double level=0, unsigned rising=1) {
    return pxieTomicResolve(table,sizeof table,1,1000000,0,0,1000,offset,rising,level);
}

static void adjustments() {
    PXIeTomicTrim data{1,2,3};
    assert(!pxieTomicTrim(nullptr,sizeof table,0,&data));
    assert(!pxieTomicTrim(table,sizeof table,0,nullptr));
    for (uint32_t i=0;i<4;++i) {
        for (uint32_t j=0;j<3;++j) put(18048+96*j+4*i,100*i+10*j);
        assert(pxieTomicTrim(table,sizeof table,i,&data));
        assert(data.offset==100*i && data.gain==100*i+10 && data.phase==100*i+20);
        for (uint32_t j=0;j<3;++j) {
            const uint32_t key=18048+96*j+4*i;
            for (uint32_t v:{0U,1023U,1024U,0x80000000U,0xffffffffU}) {
                put(key,v);
                data={1,2,3};
                assert(bool(pxieTomicTrim(table,sizeof table,i,&data))==(v<=1023));
                if (v>1023) assert(data.offset==1 && data.gain==2 && data.phase==3);
            }
            put(key,100*i+10*j);
        }
    }
    for (uint32_t invalid:{4U,0xffffffffU}) assert(!pxieTomicTrim(table,sizeof table,invalid,&data));
    PXIeTomicCompensation c{};
    assert(!pxieTomicCompensation(nullptr,sizeof table,0,50,50,&c));
    assert(!pxieTomicCompensation(table,sizeof table,0,50,50,nullptr));
    for (size_t size:{size_t(0),sizeof table-1,sizeof table+1}) {
        assert(!pxieTomicCompensation(table,size,0,50,50,&c));
        assert(!pxieTomicTrim(table,size,0,&data));
    }
    for (uint32_t i=0;i<2;++i) {
        for (uint32_t j=0;j<3;++j) put(692+12*i+4*j,0x7100+3*i+j);
        for (uint32_t mv:{50U,100U,200U,500U,1000U,2000U,5000U,10000U,20000U,50000U}) {
            unsigned j=mv<2000?0:mv<20000?1:2;
            assert(pxieTomicCompensation(table,sizeof table,i,1000000,mv,&c));
            assert(c.offset==692+12*i+4*j && c.code==0x7100+3*i+j && c.keyMV==(j==0?50U:j==1?2000U:20000U));
            assert(bool(pxieTomicCompensation(table,sizeof table,i,50,mv,&c))==(mv<=5000));
            if (mv<=5000) assert(c.keyMV==20000 && c.offset==700+12*i && c.code==0x7102+3*i);
        }
        assert(!pxieTomicCompensation(table,sizeof table,i,1000000,631,&c));
        put(692+12*i,0x10000U);
        assert(!pxieTomicCompensation(table,sizeof table,i,1000000,50,&c));
    }
    assert(!pxieTomicCompensation(table,sizeof table,2,1000000,1000,&c));
    assert(!pxieTomicCompensation(table,sizeof table,0,75,1000,&c));
}

static void corners() {
    Keys k{};
    assert(pxieTomicKeys(0,1000000,1,0,1000,1,&k)==PXIeTomicUnsupported);
    assert(pxieTomicKeys(0,50,0,0,631,1,&k)==PXIeTomicInvalid);
    assert(pxieTomicKeys(0,50,0,0,10000,1,&k)==PXIeTomicInvalid);
    assert(pxieTomicKeys(2,50,0,0,5000,1,&k)==PXIeTomicInvalid);
    assert(pxieTomicKeys(0,1000000,0,500,1000,1,&k)==PXIeTomicInvalid);
    assert(pxieTomicKeys(1,75,0,0,1000,1,&k)==PXIeTomicInvalid);
    assert(pxieTomicKeys(1,50,0,0,1000,2,&k)==PXIeTomicInvalid);
    assert(pxieTomicKeys(1,50,2,0,1000,1,&k)==PXIeTomicInvalid);
    assert(pxieTomicKeys(1,50,0,0,1000,1,nullptr)==PXIeTomicInvalid);
    assert(pxieTomicResolve(nullptr,sizeof table,1,50,0,0,1000,0,1,0).status==PXIeTomicInvalid);
    assert(pxieTomicResolve(table,sizeof table-1,1,50,0,0,1000,0,1,0).status==PXIeTomicInvalid);
    assert(pxieTomicKeys(1,1000000,0,0,1000,1,&k)==PXIeTomicOK);
    assert(k.slope==592 && k.mid==15312 && k.range==16632 && k.zero==17952);
    assert(k.lowMid==8140 && k.lowSlope==8204 && k.highMid==8172 && k.highSlope==8236);
    assert(test().status==PXIeTomicFrontData);
    put(k.slope,48000.f); put(k.mid,32768u); put(k.range,1.f); put(k.zero,0.f);
    assert(test().status==PXIeTomicTriggerData);
    put(k.lowMid,2048u); put(k.highMid,2048u); put(k.lowSlope,2700.f); put(k.highSlope,2700.f);
    auto a=test();
    assert(a.status==PXIeTomicOK && a.adc==2 && a.bandMHz==300);
    assert(a.offsetDAC==32768 && a.actualOffset==0 && a.actualRange==1);
    assert(a.lowDAC==1906 && a.highDAC==2048 && a.lowV<0 && a.highV==0);
    assert(test(0.125).offsetDAC==26768 && test(-0.125).offsetDAC==38768);
    assert(test(0.125).actualOffset==0.125 && test(-0.125).actualOffset==-0.125);
    assert(test(0,0,0).status==PXIeTomicTriggerData);
    assert(test(0.5,0.5).status==PXIeTomicOK && test(-0.5,-0.5).status==PXIeTomicOK);
    assert(test(-0.50001).status==PXIeTomicOffsetLimit);
    assert(test(0.1,-0.401).status==PXIeTomicLevelLimit);
    assert(test(-0.1,0.401).status==PXIeTomicLevelLimit);
    for (float v: {std::numeric_limits<float>::infinity(),-std::numeric_limits<float>::infinity(),
                   std::numeric_limits<float>::quiet_NaN()}) {
        assert(test(v).status==PXIeTomicOffsetLimit && test(0,v).status==PXIeTomicLevelLimit);
        for (auto key: {k.slope,k.mid,k.zero,k.range,k.lowMid,k.lowSlope,k.highMid,k.highSlope}) {
            auto old=pxieTomicU32(table,key);
            put(key,v);
            assert(test().status!=PXIeTomicOK);
            put(key,old);
        }
    }
    put(k.slope,75000.f);
    assert(test(0.5).status==PXIeTomicOffsetLimit && test(-0.5).status==PXIeTomicOffsetLimit);
    put(k.highSlope,5000.f);
    assert(test(0,0.5).highDAC==4095);
    put(k.lowSlope,5000.f);
    assert(test(0,-0.5).lowDAC==0);
}

int main(int argc, char **argv) {
    if (argc==1) {
        adjustments();
        corners();
        puts("Tomic controls: invalid inputs, unity, limits, non-finite fields, clipping and polarity passed");
        return 0;
    }
    assert(argc==2);
    std::ifstream file(argv[1],std::ios::binary);
    assert(file.read(reinterpret_cast<char *>(table),sizeof table) && file.peek()==EOF);
    unsigned i,ohm,ac,bw,mv,rising;
    double offset,level;
    std::cout << std::setprecision(17);
    while (std::cin >> i >> ohm >> ac >> bw >> mv >> offset >> rising >> level) {
        auto p=pxieTomicResolve(table,sizeof table,i,ohm,ac,bw,mv,offset,rising,level);
        const auto &k=p.keys;
        for (auto x:{p.status,p.bandMHz,p.adc,k.slope,k.mid,k.range,k.zero,k.lowMid,k.lowSlope,
                     k.highMid,k.highSlope,p.offsetDAC,p.lowDAC,p.highDAC}) std::cout << x << ' ';
        std::cout << p.actualOffset << ' ' << p.actualRange << ' ' << p.lowV << ' ' << p.highV << '\n';
    }
    return std::cin.eof()?0:1;
}
