#include "band_fixture.hpp"
#include "../Shared/Headers/TomicSense.h"
#include "../Shared/Headers/StreamRing.h"
#include <climits>
#include <cstdio>
#include <cstring>

// Exercise every allowed level for both inputs and both polarities. A
// fine step can round to the same DAC code as its neighbor on a real card.
int main(int argc,char **argv) {
    const bool codes=argc==2 && !std::strcmp(argv[1],"--codes");
    const bool archived=codes || (argc==2 && !std::strcmp(argv[1],"--image"));
    assert(argc==1 || archived);
    auto cal=terminatedBands(withBands(tableFixture()));
    if (archived) {
        assert(std::fread(cal.image,1,sizeof cal.image,stdin)==sizeof cal.image);
        assert(std::fgetc(stdin)==EOF);
    }
    for (int n:{INT_MIN,-501,501,INT_MAX}) assert(!pxieRecordSetpoint(1000,n,0,1,PXIeStampAPI));
    assert(!pxieRecordSetpoint(3,1,0,1,PXIeStampAPI));
    assert(!pxieRecordSetpoint(50,1,2,0,PXIeStampAPI));
    assert(!pxieRecordSetpoint(50,1,1,2,PXIeStampAPI));
    assert(!pxieRecordSetpoint(50,1,0,1,PXIeStampAPI+1));
    unsigned accepted=0,denied=0,points=0,added=0,overlap=0,minCodes=1002,maxCodes=0;
    unsigned gaps[501]{},missing=0;
    for (unsigned span:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u})
    for (unsigned band:{20u,175u,300u}) {
        const auto preset=pxieTomicLivePreset(span,band);
        bool seen[65536]{};
        for (unsigned i=0;i<2;++i) for (unsigned up=0;up<2;++up) {
            for (int n=-500;n<=500;++n) {
                const uint32_t k=pxieRecordSetpoint(span,n,i,up,PXIeStampAPI);
                assert(k && k<=65535 && !seen[k] && pxieInputChannel(k)==i);
                seen[k]=true;
                const bool extra=n%5!=0;
                const auto old=pxieRecordSetpoint(span,n,i,up,PXIeRecordLevelAPI-1);
                assert(bool(pxieRecordLevel(k))==extra && old==(extra?0:k));
                if (!extra) assert(k==pxieInputSetpoint(span,n/5,i,up,PXIeStampAPI));
                else {
                    const auto mag=unsigned(n<0?-n:n);
                    assert(k==(8+mag/128)*4096+mag%128*8+4*(n<0)+2*(1-up)+i);
                    assert(!pxieSenseKeyValid(k,PXIeStampAPI) && !pxieInputKeyValid(k,PXIeRecordLevelAPI-1));
                    assert(!PXIeRingWaitMarker(preset,k,PXIeStampAPI));
                    ++added;
                }
                PXIeSenseChoice level{};
                assert(pxieInputLevel(k,span,&level) && level.input==i && level.rising==up &&
                       level.levelUV==n*int(span)/2 && !pxieInputLevel(k,span,nullptr));
            }
            for (unsigned z=0;z<(span<=5000?4u:2u);++z) {
                unsigned previous=0,distinct=0;
                for (int n=-500;n<=500;++n) {
                    const unsigned raw=pxieRecordSetpoint(span,n,i,up,PXIeStampAPI);
                    const unsigned mask=((z&1)<<(24+i))|((z>>1)<<(26+i));
                    PXIeTomicPlan p{};
                    if (!pxieInputPlanForPreset(cal.image,sizeof cal.image,raw|mask,preset,&p)) {
                        // A real table can round the rearm comparator outside
                        // the guard just inside 10% of span. Never widen it.
                        assert(archived && n%5!=0 && z<2 && abs(n)<200);
                        PXIeTomicPreset cfg{};
                        PXIeTomicPosition pos{};
                        PXIeSenseChoice v{};
                        assert(pxieInputFromSweep(raw|mask,preset,PXIeStampAPI,&v,&pos,&cfg));
                        const auto t=pxieTomicResolveWidth(cal.image,sizeof cal.image,i,1000000,0,cfg.filterMHz,
                                                           span,0,up,v.levelUV/1e6,0);
                        assert(t.status==PXIeTomicOK && (up ? t.lowV<-.157*(span/1000.):t.highV>.157*(span/1000.)));
                        if (codes) {
                            const uint32_t row[]={raw|mask,0,0,0};
                            assert(std::fwrite(row,sizeof row,1,stdout)==1);
                        }
                        ++gaps[abs(n)];
                        ++missing;
                        continue;
                    }
                    if (codes) {
                        const uint32_t row[]={raw|mask,p.offsetDAC,p.lowDAC,p.highDAC};
                        assert(std::fwrite(row,sizeof row,1,stdout)==1);
                    }
                    const auto code=up?p.highDAC:p.lowDAC;
                    assert(code>=previous && p.lowV<p.highV && p.adc==i*2);
                    if (code!=previous) ++distinct; else ++overlap;
                    previous=code;
                    ++points;
                    const double error=(up?p.highV:p.lowV)*1e6-n*int(span)/2;
                    assert(error>=-.751*span && error<=.751*span);
                    if (archived || n%5==0) continue;
                    // 1/4000 units make both 1/32 centers and 1/2000
                    // thresholds exact, even on the smallest span.
                    for (int shift=-4;shift<=4;++shift) for (unsigned h=0;h<4;++h) {
                        if (span==5000 && (z&2) && shift) continue;
                        const int width[]={0,1,5,10};
                        const int rel=2*n-125*shift, gap=(up?-40:40)*width[h];
                        const bool ok=abs(rel)<=1000 && (!h || (abs(2*n+gap)<=1100 && abs(rel+gap)<=1100));
                        const auto base=pxieTomicRingKey(preset,i?0:shift,i?shift:0,(z&1)<<i,(z>>1)<<i);
                        const unsigned k=(base&0xfff0000u)|raw|(h<<10);
                        PXIeSenseChoice t{};
                        PXIeTomicPosition pos{};
                        PXIeTomicPreset cfg{};
                        PXIeTomicPlan plan{};
                        assert(base && bool(pxieInputFromSweep(k,preset,PXIeStampAPI,&t,&pos,&cfg))==ok);
                        assert(bool(pxieInputPlanForPreset(cal.image,sizeof cal.image,k,preset,&plan))==ok);
                        if (ok) {
                            if (!shift) assert((up?plan.highV:plan.lowV)==(up?p.highV:p.lowV));
                            assert(t.levelUV==n*int(span)/2 && pxieInputHysteresisPercent(k)==unsigned(width[h]));
                            ++accepted;
                        } else ++denied;
                    }
                }
                assert(distinct>201 && distinct<=1001);
                if (distinct<minCodes) minCodes=distinct;
                if (distinct>maxCodes) maxCodes=distinct;
            }
        }
    }
    assert(points+missing==408408 && added==96000 && (archived || (accepted && denied)));
    if (codes) return 0;
    for (unsigned i=0;i<=500;i++) if (gaps[i]) std::printf("Skipped magnitude %u: %u points\n",i,gaps[i]);
    std::printf("Record thresholds: %u grid points, %u added selectors, %u to %u active DAC codes, "
                "%u adjacent ties, %u shifted settings, %u rejections\n",
                points,added,minCodes,maxCodes,overlap,accepted,denied);
}
