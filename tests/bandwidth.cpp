#include "band_fixture.hpp"
#include "../Shared/Headers/TomicSense.h"
#include <cstdio>

static void coverage() {
    unsigned count=0;
    for (uint64_t key=0;key<65536;++key) {
        PXIeTomicPreset cfg{};
        auto slot=key>>14,raw=key&0x3fff;
        auto mv=raw==0x3001 ? 20000:raw==0x3002 ? 50000:raw;
        bool wanted=slot<3 && (mv==50 || mv==100 || mv==200 || mv==500 || mv==1000 || mv==2000 || mv==5000 || mv==10000 || mv==20000 || mv==50000);
        assert(bool(pxieTomicPreset(key,PXIeStampAPI,&cfg))==wanted);
        const auto bits=analog::preset(key);
        assert(bool(bits)==wanted);
        assert(!pxieTomicPreset(key|(1ull<<32),PXIeStampAPI,&cfg));
        assert(!analog::preset(key|(1ull<<32)));
        if (!wanted) continue;
        ++count;
        assert(cfg.rangeMV==mv && cfg.bandMHz==(slot==0?20u:slot==1?175u:300u));
        assert(cfg.filterMHz==(cfg.bandMHz==300?0:cfg.bandMHz));
        assert(pxieTomicLivePreset(mv,cfg.bandMHz)==key);
        assert((bits>>32)==(mv<=100?16:(mv==200 || mv==2000 || mv==20000)?8:4) && (bits&(1u<<24)));
        assert(((bits>>30)&3)==(slot+1)%3);
        for (unsigned v=89;v<=135;++v) {
            bool old=(slot==0 || v>=114) && (mv>=20000 ? v>=135 : mv>=1000 ? (mv==1000 || v>=103 || (v>=100 && mv==10000)):
                                            mv==50 ? v>=130 : v>=126);
            assert(bool(pxieTomicPreset(key,0x51600000+v-5,&cfg))==old);
            if (old) assert(cfg.bandMHz==(v<98 || slot==2?300:slot==1?175:20));
        }
    }
    assert(count==30);
    for (auto value:{20000u,50000u,0x3000u,0x3003u}) {
        PXIeTomicPreset p{};
        assert(!pxieTomicPreset(value,PXIeStampAPI,&p) && !analog::preset(value));
    }
    for (auto alias:{0x3001u,0x3002u}) assert(!pxieTomicLivePreset(alias,20));
    PXIeTomicPreset cfg{};
    assert(!pxieTomicPreset(1000,PXIeStampAPI,nullptr));
    assert(!pxieTomicPreset(1000,0x51600053,&cfg));
    assert(!pxieTomicPreset(1000,PXIeStampAPI+1,&cfg));
    assert(!pxieTomicLivePreset(1000,0) && !pxieTomicLivePreset(0x43e8,20));
    assert(!pxieTomicLivePreset(1000,500) && !pxieTomicLivePreset(1000,(1ull<<32)+20));
}

static void verify(const AnalogCal &cal,bool emit,bool small,bool minimum=false,bool wide=false) {
    unsigned checked=0;
    for (unsigned span:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u}) {
        if (wide!=(span>=20000) || (minimum ? span!=50:span==50 || small!=(span<1000))) continue;
        analog::Profile presets[3];
        unsigned j=0;
        for (unsigned band:{20u,175u,300u}) {
            auto request=pxieTomicLivePreset(span,band);
            auto &profile=presets[j++];
            assert(profile.resolve(cal,true,request));
            assert(profile.word()==analog::preset(request) && profile.sameInputs(profile));
            for (unsigned n=0;n+1<j;++n) assert(!profile.sameInputs(presets[n]));
            for (unsigned k=1;k<=100;++k) {
                const bool centered=k<=32;
                unsigned id=centered?k:k-32;
                const unsigned i=(id-1)&1,rising=((id-1)&2)==0;
                PXIeTomicPlan p{};
                analog::FullEdge path{};
                int level=0;
                if (centered) {
                    PXIeSenseChoice c{};
                    if (span==50 && (id-1)/8%2) {
                        assert(!pxieSenseChoice(id,span,&c) && !pxieSensePlanForPreset(cal.image,sizeof cal.image,id,request,&p));
                        continue;
                    }
                    assert(pxieSenseChoice(id,span,&c) && c.input==i && c.rising==rising);
                    level=c.levelUV/1000;
                    assert(pxieSensePlanForPreset(cal.image,sizeof cal.image,id,request,&p));
                } else {
                    PXIeTomicEdgeChoice c{};
                    assert(pxieTomicEdgeChoice(id,&c) && c.input==i && c.rising==rising);
                    level=c.levelMV;
                    const int limit=span<=100?0:span==200?5:span==500?20:40;
                    assert(limit==pxieTomicInternalLimitMV(span));
                    if (wide) assert(!pxieTomicEdgePlanForAPI(cal.image,sizeof cal.image,id,profile.filterMHz(),
                                                             span,PXIeTomicWideAPI-1,&p));
                    if (minimum) assert(!pxieTomicEdgePlanForAPI(cal.image,sizeof cal.image,id,profile.filterMHz(),
                                                                 span,PXIeTomic50mVAPI-1,&p));
                    if (small) assert(!pxieTomicEdgePlanForAPI(cal.image,sizeof cal.image,id,profile.filterMHz(),
                                                             span,PXIeTomicSmallAPI-1,&p));
                    if (level < -limit || level>limit) {
                        assert(!pxieTomicEdgePlanForRange(cal.image,sizeof cal.image,id,profile.filterMHz(),span,&p));
                        continue;
                    }
                    path.channel=i;
                    path.rising=rising;
                    assert(path.profile.resolve(cal,rising,request) && path.profile.sameInputs(profile));
                    assert(path.planReverse(cal));
                    assert(pxieTomicEdgePlanForRange(cal.image,sizeof cal.image,id,profile.filterMHz(),span,&p));
                }
                assert(p.status==PXIeTomicOK && p.bandMHz==band && p.lowV<p.highV &&
                       p.offsetDAC==profile.bias[i][analog::center]);
                ++checked;
                if (emit) {
                    std::printf("%u %u %llu %u %u %u %d %u %u %u %u %u %u %u %u %u %.17g %.17g %.17g %.17g\n",
                        span,band,(unsigned long long)profile.word(),k,i,rising,level,p.offsetDAC,
                        profile.bias[i][analog::up],profile.bias[i][analog::down],
                        profile.cap[i],p.lowDAC,p.highDAC,path.reverse[0],path.reverse[1],path.reverse[2],
                        p.actualOffset,p.actualRange,p.lowV,p.highV);
                }
            }
        }
    }
    assert(checked==(wide?600u:minimum?60u:small?444u:1200u));
}

// A 6.25 mV excursion must not inherit the 12,000-count upper
// bound. Exercise both boundaries on both inputs of the 1 MΩ path.
static void checkMinimum() {
    for (unsigned i:{0u,1u}) {
        for (auto mv:{50u,100u}) {
            const unsigned lo=mv==50 ? 250:500;
            const unsigned hi=mv==50 ? 375:12000;
            for (auto delta:{lo-1,lo,hi,hi+1}) {
                auto cal=tableFixture();
                PXIeTomicKeys key{};
                assert(pxieTomicKeys(i,1000000,0,20,mv,1,&key)==PXIeTomicOK);
                const float slope=float(8000.*delta/mv);
                std::memcpy(cal.image+key.slope,&slope,sizeof slope);
                resealModel(cal);
                analog::Profile tested;
                assert(tested.resolve(cal,true,mv)==(lo<=delta && delta<=hi));
            }
        }
    }
}

int main(int argc,char **argv) {
    coverage();
    auto cal=tableFixture();
    const bool small=argc==2 && !std::strcmp(argv[1],"--small");
    const bool minimum=argc==2 && !std::strcmp(argv[1],"--50mv");
    const bool wide=argc==2 && !std::strcmp(argv[1],"--wide");
    if (wide || minimum || small || (argc==2 && !std::strcmp(argv[1],"--image"))) {
        assert(std::fread(cal.image,1,sizeof cal.image,stdin)==sizeof cal.image);
        assert(std::getc(stdin)==EOF && !std::ferror(stdin));
        resealModel(cal);
        verify(cal,true,small,minimum,wide);
        return 0;
    }
    assert(argc==1);
    checkMinimum();
    verify(withBands(cal),false,false);
    verify(withBands(cal),false,true);
    verify(withBands(cal),false,false,true);
    verify(withBands(cal),false,false,false,true);
    std::puts("Bandwidth: 65536 encodings, 30 presets, 912 centered and 1392 full-rate choices");
}
