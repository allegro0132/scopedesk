#include "../Shared/Headers/TomicTables.h"
#include <cassert>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <initializer_list>
#include <limits>

static uint8_t image[0x7000];
static void store(unsigned input,unsigned rising,unsigned bits) {
    const auto index=8048+4*(2*input+rising);
    for (int n=0;n<4;++n) image[index+n]=uint8_t(bits>>(8*n));
}
static unsigned binary(float value) {
    unsigned bits;
    static_assert(sizeof bits==sizeof value);
    std::memcpy(&bits,&value,sizeof bits);
    return bits;
}

int main(int argc,char **argv) {
    PXIeTomicTiming value{};
    if (argc==2 && std::strcmp(argv[1],"--oracle")==0) {
        unsigned input,rising,d,bits;
        for (;;) {
            const int n=std::scanf("%u %u %u %x",&input,&rising,&d,&bits);
            if (n==EOF) return std::ferror(stdin) ? 1:0;
            if (n!=4 || input>1 || rising>1) return 2;
            std::memset(image,0xff,sizeof image);
            store(input,rising,bits);
            if (!pxieTomicTiming(image,sizeof image,input,rising,d,&value)) return 3;
            std::printf("%08x %d %d\n",binary(float(value.seconds)),value.clocks,value.samples);
        }
    }
    assert(argc==1);
    unsigned count=0;
    for (unsigned i=0;i<4;++i) store(i/2,i%2,binary((i-1.5f)*0.25e-6f));
    for (unsigned i=0;i<4;++i) {
        assert(pxieTomicTiming(image,sizeof image,i/2,i%2,1,&value));
        assert(value.seconds==double((i-1.5f)*0.25e-6f));
    }
    // Exercise both sides of ties and integer clock transitions.
    for (unsigned d:{1,500,1250,2500,5000,6250,12500}) {
        for (unsigned n:{0,1,2,5,128,1000}) {
            for (double x:{(n+0.5)*(d/2.5e9),n/312500000.}) {
                const float v=float(x);
                for (float f:{std::nextafter(v,0.f),v,std::nextafter(v,1.f)}) {
                    for (float s:{f,-f}) {
                        store(1,0,binary(s));
                        assert(pxieTomicTiming(image,sizeof image,1,0,d,&value));
                        const double a=std::abs(double(s));
                        const int sign=s<0 ? -1:1;
                        assert(value.seconds==s);
                        assert(value.clocks==sign*std::ceil(a*312500000.));
                        assert(value.samples==sign*std::floor(a/(d/2.5e9)+0.5));
                        ++count;
                    }
                }
            }
        }
    }
    value={1.,2,3};
    for (unsigned bits:{0x7f800000u,0xff800000u,0xffffffffu,0x7fc00000u,0x7f7fffffu,
                        0xff7fffffu,binary(0.86f),binary(-1.f)}) {
        store(1,1,bits);
        assert(!pxieTomicTiming(image,sizeof image,1,1,12500,&value));
    }
    assert(!pxieTomicTiming(nullptr,sizeof image,0,0,1,&value));
    assert(!pxieTomicTiming(image,sizeof image,0,0,1,nullptr));
    assert(!pxieTomicTiming(image,sizeof image-1,0,0,1,&value));
    assert(!pxieTomicTiming(image,sizeof image,2,0,1,&value));
    assert(!pxieTomicTiming(image,sizeof image,0,2,1,&value));
    for (unsigned d:{0u,2u,1251u,~0u}) assert(!pxieTomicTiming(image,sizeof image,0,0,d,&value));
    assert(value.seconds==1. && value.clocks==2 && value.samples==3);
    std::printf("Analog delay: four field keys, %u quantization cases and bad data guards passed\n",count);
}
