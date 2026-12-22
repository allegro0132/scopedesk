#include "../Shared/Headers/TomicTriggerFilter.h"
#include <cassert>
#include <cmath>
#include <cstring>
#include <fstream>
#include <iomanip>
#include <iostream>
#include <limits>

namespace {
uint8_t table[0x7000];

template<class T> void store(uint32_t pos,T value) {
    static_assert(sizeof(T)==4);
    assert(pos%4==0 && pos+4<=sizeof table);
    std::memcpy(table+pos,&value,4);
}

void front(uint32_t slope,uint32_t mid,uint32_t range,uint32_t zero,float span) {
    store(slope,2048.f);
    store(mid,31234u);
    store(range,span);
    store(zero,0.000125f);
}

void fixture() {
    store(8040,150u);
    store(8044,70u);
    store(720,31314u);
    store(724,32211u);
    for (unsigned ch:{0u,1u,2u}) for (unsigned rise:{0u,1u}) {
        const unsigned base=8128+4*(2*ch+rise);
        store(base,1813u+100*ch+rise*17);
        store(base+32,2022u+100*ch+rise*17);
        store(base+64,1500.f+80*ch+rise*5);
        store(base+96,1650.f+80*ch+rise*5);
    }
    front(644,8796,10716,12636,6.f);
    front(644,8828,10748,12668,5.75f);
    front(680,14400,15720,17040,11.f);
    for (unsigned src:{0u,1u}) for (unsigned z:{50u,1000000u}) for (unsigned ac:{0u,1u})
        for (unsigned mhz:{0u,20u,175u}) {
            PXIeTomicKeys k{};
            assert(pxieTomicKeys(src,z,ac && z==50,mhz,1000,0,&k)==PXIeTomicOK);
            front(k.slope,k.mid,k.range,k.zero,z==50 && ac ? 1.2f:1.125f);
        }
}

int compare(unsigned src,PXIeTomicInput c,unsigned rise,int shape,double level,double width) {
    PXIeTomicFilterPlan p{};
    const int ok=pxieTomicTriggerFilter(table,sizeof table,c,src,rise,shape,level,width,&p);
    if (src==2 && shape==2 && c.ac) {
        assert(!ok);
        return 0;
    }
    assert(ok);
    const bool ext=src==2, hf=shape==1,lf=shape==2;
    const bool ac=ext && c.ac;
    assert(p.source==src && p.sourceMask==(1u<<src) && p.rising==rise && p.filter==unsigned(shape));
    assert(p.invertedScale==hf && p.routeRising==(rise^(hf && !ac)));
    assert(p.mux==(hf ? 1u:lf ? 3u:2u));
    assert(p.mode==(hf ? (ac ? 6u:4u):lf ? 3u:ac ? 2u:1u));
    assert(p.coupling==(hf ? (ac ? 10477u:10067u):lf ? 10075u:ac ? 10045u:10050u));
    assert(p.offsetDAC==31234u-int(c.offsetV*2048));
    assert(p.offset==c.offsetV+double(0.000125f));
    const bool zero=lf || (!hf && ac);
    assert(p.requestedCenter==(zero ? 0.:c.offsetV));
    assert(p.comparatorCenter==(zero ? 0.:p.offset));
    assert(p.lowerRequest<=level && p.upperRequest>=level);
    assert((rise ? p.upperRequest:p.lowerRequest)==level);
    const double sign=hf ? -1.:1.;
    const double lo=sign*(p.lowerRequest-p.comparatorCenter)/p.span-(rise?0.0275:0.);
    const double hi=sign*(p.upperRequest-p.comparatorCenter)/p.span+(rise?0.:0.0275);
    assert(p.lowDAC==std::floor(1813+100*src+rise*17+lo*(1500+80*src+rise*5)+0.5));
    assert(p.highDAC==std::floor(2022+100*src+rise*17+hi*(1650+80*src+rise*5)+0.5));
    if (shape==0 && !ext) {
        auto base=pxieTomicResolveWidth(table,sizeof table,src,c.ohm,c.ohm==50 && c.ac,
                                       c.filterMHz,c.rangeMV,c.offsetV,rise,level,width);
        assert(base.status==PXIeTomicOK && base.offsetDAC==p.offsetDAC &&
               base.lowDAC==p.lowDAC && base.highDAC==p.highDAC);
    }
    if (shape==0 && ext) {
        PXIeTomicBNC bnc{};
        assert(pxieTomicTrigBNC(table,sizeof table,c.ohm,c.ac,rise,int(std::lround(level*1000)),
                                unsigned(std::lround(width*1000)),&bnc));
        assert(bnc.levels.lowDAC==p.lowDAC && bnc.levels.highDAC==p.highDAC);
    }
    return 1;
}

void verify() {
    fixture();
    unsigned cases=0;
    for (unsigned src:{0u,1u,2u}) for (unsigned z:{50u,1000000u}) for (unsigned ac:{0u,1u})
        for (unsigned rise:{0u,1u}) for (unsigned band:{0u,20u,175u}) {
            if (src==2 && band) continue;
            const unsigned range=src==2 ? (z==50 ? 5000u:10000u):1000u;
            for (int shape:{0,1,2}) for (int i=-100;i<=100;++i) for (double w:{0.,.025,.100}) {
                PXIeTomicInput c{z,ac,band,range,src==2 ? 0.:(src ? -.0625:.0625)};
                cases+=compare(src,c,rise,shape,i/1000.,w);
            }
        }
    assert(cases==98892);
    PXIeTomicInput in{1000000,1,0,1000,.0625};
    PXIeTomicFilterPlan out{};
    out.source=99;
    auto reject=[&](PXIeTomicInput c,unsigned src,unsigned rise,unsigned filter,double level,double width) {
        assert(!pxieTomicTriggerFilter(table,sizeof table,c,src,rise,filter,level,width,&out));
        assert(out.source==99);
    };
    reject(in,3,0,0,0,0);
    reject(in,0,2,0,0,0);
    reject(in,0,0,3,0,0);
    reject(in,2,0,1,0,0);
    reject(in,0,1,0,-.44,0);
    reject(in,0,1,2,.55,0);
    reject(in,0,1,2,-.4,.11);
    reject(in,1,0,2,.4,.11);
    reject(in,0,0,1,0,-.002);
    reject(in,0,0,1,NAN,0);
    reject(in,0,0,1,0,INFINITY);
    reject({50,0,175,5000,0},2,0,2,0,0);
    reject({50,0,0,10000,0},2,0,2,0,0);
    reject({50,2,0,1000,0},0,1,1,0,0);
    reject({50,0,0,1000,NAN},0,1,2,0,0);
    reject({1000000,1,0,10000,0},2,0,2,0,0);
    for (unsigned shape:{0u,1u,2u}) {
        assert(!pxieTomicTriggerFilter(nullptr,sizeof table,in,0,1,shape,0,0,&out));
        assert(!pxieTomicTriggerFilter(table,sizeof table-1,in,0,1,shape,0,0,&out));
        assert(!pxieTomicTriggerFilter(table,sizeof table,in,0,1,shape,0,0,nullptr));
    }
    store(8192,std::numeric_limits<float>::quiet_NaN());
    for (unsigned shape:{0u,1u,2u}) reject(in,0,0,shape,0,0);
    std::cout<<"Trigger filters: "<<cases<<" codes, three sources, separate coupling, direction and guard checks\n";
}

void emit(const char *path) {
    std::ifstream file(path,std::ios::binary);
    assert(file && file.read(reinterpret_cast<char *>(table),sizeof table));
    assert(file.peek()==std::char_traits<char>::eof());
    PXIeTomicInput c{};
    unsigned src,rise,shape;
    double level,width;
    std::cout<<std::setprecision(17);
    while (std::cin>>src) {
        assert(std::cin>>c.ohm>>c.ac>>c.filterMHz>>c.rangeMV>>c.offsetV>>rise>>shape>>level>>width);
        PXIeTomicFilterPlan p{};
        assert(pxieTomicTriggerFilter(table,sizeof table,c,src,rise,shape,level,width,&p));
        auto &k=p.keys;
        for (unsigned x:{p.source,p.filter,p.sourceMask,p.coupling,p.mode,p.mux,p.rising,p.routeRising,
                         p.invertedScale,p.offsetDAC,p.lowDAC,p.highDAC,k.slope,k.mid,k.range,k.zero,
                         k.lowMid,k.lowSlope,k.highMid,k.highSlope}) std::cout<<x<<" ";
        std::cout<<p.span<<" "<<p.offset<<" "<<p.requestedCenter<<" "<<p.comparatorCenter<<" "
                 <<p.lowerRequest<<" "<<p.upperRequest<<"\n";
    }
    assert(std::cin.eof());
}
} // namespace

int main(int argc,char **argv) {
    if (argc==1) verify();
    else if (argc==2) emit(argv[1]);
    else return 2;
    return 0;
}
