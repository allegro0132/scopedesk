#include "band_fixture.hpp"
#include "../Shared/Headers/TomicSense.h"
#include <cstdio>
#include <cstring>
#include <climits>

// Exhaust the normalized grid. Only the archived, redacted numeric image
// is accepted on stdin. No hardware simulator is attached to this test.
int main(int argc,char **argv) {
    const bool emit=argc==2 && !std::strcmp(argv[1],"--image");
    assert(emit || argc==1);
    auto cal=terminatedBands(withBands(tableFixture()));
    if (emit) {
        assert(std::fread(cal.image,1,sizeof cal.image,stdin)==sizeof cal.image);
        assert(std::fgetc(stdin)==EOF);
    }
    constexpr unsigned spans[]={50,100,200,500,1000,2000,5000,10000,20000,50000};
    unsigned trials=0,added=0,fract=0,blocked=0,more=0;
    for (int n:{INT_MIN,-101,101,INT_MAX})
        assert(!pxieInputSetpoint(50000,n,0,1,PXIeStampAPI));
    assert(!pxieInputSetpoint(1000,1,2,0,PXIeStampAPI));
    assert(!pxieInputSetpoint(2000,1,0,2,PXIeStampAPI));
    assert(!pxieInputSetpoint(123,1,0,0,PXIeStampAPI));
    for (auto span:spans) for (auto band:{20u,175u,300u}) {
        const auto preset=pxieTomicLivePreset(span,band);
        for (unsigned i=0;i<2;++i) for (unsigned up=0;up<2;++up)
        for (unsigned z=0;z<(span<=5000?4u:2u);++z) {
            unsigned previous=0;
            const unsigned mask=((z&1)<<(24+i))|((z>>1)<<(26+i));
            for (int n=-100;n<=100;++n) {
                const auto raw=pxieInputSetpoint(span,n,i,up,PXIeStampAPI);
                const auto old=pxieInputSetpoint(span,n,i,up,PXIeFineInputAPI-1);
                const unsigned magnitude=n<0 ? unsigned(-n):unsigned(n);
                const int uv=int(span)*n*5/2;
                const bool fine=(n%2 || uv%1000);
                assert(raw && bool(pxieFineInput(raw))==fine && pxieInputChannel(raw)==i);
                assert(old==(fine?0:raw));
                const uint32_t extended=0xe000u|magnitude<<3|(n<0?4:0)|(up?0:2)|i;
                PXIeSenseChoice c{};
                assert(bool(pxieInputLevel(extended,span,&c))==fine);
                assert(!pxieInputKeyValid(extended,PXIeFineInputAPI-1));
                if (fine) {
                    assert(raw==extended && !pxieSenseChoice(raw,span,&c));
                    assert(c.input==i && c.rising==up && c.levelUV==uv);
                    ++added;
                    if (uv%1000) ++fract;
                }
                PXIeTomicPosition pos{};
                PXIeTomicPreset cfg{};
                unsigned key=raw|mask;
                assert(pxieInputFromSweep(key,preset,PXIeStampAPI,&c,&pos,&cfg));
                assert(c.input==i && c.rising==up && c.levelUV==uv && cfg.rangeMV==span);
                PXIeTomicPlan p{};
                if (!pxieInputPlanForPreset(cal.image,sizeof cal.image,key,preset,&p)) {
                    fprintf(stderr,"unavailable span=%u band=%u key=%x uv=%d\n",span,band,key,uv);
                    return 2;
                }
                unsigned code=up?p.highDAC:p.lowDAC;
                assert(code>previous && p.lowV<p.highV);
                previous=code;
                const auto active=up?p.highV:p.lowV;
                const auto error=active*1e6-uv;
                assert(error>=-.751*span && error<=.751*span);
                if (emit) std::printf("%u %u %u %u %u %d %u %u %u %.17g %.17g %.17g %.17g\n",
                    span,band,key,i,up,uv,p.offsetDAC,p.lowDAC,p.highDAC,
                    p.actualRange,p.actualOffset,p.lowV,p.highV);
                ++trials;
                if (!fine || emit) continue;
                // The limits on shifted positions and the rearm threshold
                // use two reference points. Work in 1/800 of the span.
                for (int bias=-4;bias<=4;++bias) for (unsigned h=0;h<4;++h) {
                    if (span==5000 && z>=2 && bias) continue;
                    const int pc[]={0,1,5,10};
                    const int rel=2*n-25*bias,change=(up?-8:8)*pc[h];
                    const bool legal=abs(rel)<=200 && (!h || (abs(2*n+change)<=220 && abs(rel+change)<=220));
                    const unsigned posKey=pxieTomicRingKey(preset,i ? 0:bias,i ? bias:0,
                        (z&1)<<i,(z>>1)<<i);
                    const auto custom=(posKey&0xfff0000u)|raw|(h<<10);
                    assert(posKey && bool(pxieInputFromSweep(custom,preset,PXIeStampAPI,&c,&pos,&cfg))==legal);
                    PXIeTomicPlan shifted{};
                    assert(bool(pxieInputPlanForPreset(cal.image,sizeof cal.image,custom,preset,&shifted))==legal);
                    if (legal) ++more;else ++blocked;
                }
            }
        }
    }
    assert(trials==82008 && added && fract && (emit || (blocked && more)));
    if (!emit) std::printf("Fine comparator: %u requests, %u new, %u fractional mV, %u shifted, %u rejected\n",
                          trials,added,fract,more,blocked);
}
