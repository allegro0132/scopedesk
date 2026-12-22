#include "edge_bus.hpp"
#include "band_fixture.hpp"
#include "../Shared/Headers/TomicSense.h"
#include <cstdio>
#include <cstring>

static int whole(const PXIeSenseChoice &choice) {
    assert(choice.levelUV%1000==0);
    return choice.levelUV/1000;
}

static void verify(const AnalogCal &cal,bool emit) {
    for (uint32_t span:{1000u,2000u,5000u,10000u}) {
        analog::Profile profile;
        assert(profile.resolve(cal,true,span));
        for (unsigned k=1;k<=PXIeSenseChoices;++k) {
            PXIeSenseChoice c{};
            PXIeTomicPlan p{};
            const unsigned s=k-1;
            assert(pxieSenseChoice(k,span,&c) && c.input==(s%2) && c.rising==(s%4<2));
            assert(whole(c)==int(span/20)*int(2+s/8)*(s%8>=4?-1:1));
            if (!pxieSensePlan(cal.image,sizeof cal.image,k,span,&p)) {
                fprintf(stderr,"unusable passive level %u %u %d\n",span,k,whole(c));
                assert(false);
            }
            assert(p.offsetDAC==profile.bias[c.input][analog::center]);
            assert(p.status==PXIeTomicOK && p.lowV<p.highV);
            assert((p.lowV>0)==(whole(c)>0) && (p.highV>0)==(whole(c)>0));
            if (emit) {
                printf("%u %u %u %u %d %u %u %u %.17g %.17g %.17g %.17g\n",
                       span,k,c.input,c.rising,whole(c),p.offsetDAC,p.lowDAC,p.highDAC,
                       p.actualOffset,p.actualRange,p.lowV,p.highV);
            }
            for (auto addr:{p.keys.range,p.keys.slope,p.keys.lowSlope,p.keys.highSlope,
                           p.keys.lowMid,p.keys.highMid,p.keys.mid}) {
                auto bad=cal;
                std::memset(bad.image+addr,0xff,4);
                PXIeTomicPlan scratch{};
                assert(!pxieSensePlan(bad.image,sizeof bad.image,k,span,&scratch));
            }
        }
    }
}

static void fine(const AnalogCal &cal,bool emit,bool small=false,bool minimum=false,bool wide=false) {
    unsigned count=0;
    for(unsigned band:{20u,175u,300u}) for(unsigned span:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u}) {
        if (wide!=(span>=20000) || (minimum ? span!=50:span==50 || (span<1000)!=small)) continue;
        unsigned seen[2][2][2][51]{};
        const auto preset=pxieTomicLivePreset(span,band);
        for (unsigned id=0;id<PXIeSenseGridCount;++id) {
            const auto k=pxieSenseGridKey(id);
            PXIeSenseChoice c{};
            PXIeTomicPlan p{};
            if (((k<=32 ? 20+10*((k-1)/8):20+(k-256)/8)*span)%200) {
                assert(!pxieSenseChoice(k,span,&c) && !pxieSensePlanForPreset(cal.image,sizeof cal.image,k,preset,&p));
                continue;
            }
            ++count;
            assert(pxieSenseChoice(k,span,&c) && c.input<=1 && c.rising<=1);
            assert(pxieSenseKeyValid(k,PXIeSenseGridAPI-1)==(id<32));
            assert(!pxieSenseKeyValid(k|(1ull<<32),PXIeStampAPI));
            const int m=whole(c)<0 ? -whole(c):whole(c);
            const int step=200*m/int(span);
            assert(200*m==int(span)*step && step>=20 && step<=50);
            assert((step%10==0)==(id<32) && !seen[c.input][c.rising][whole(c)<0][step]++);
            assert(pxieSensePlanForPreset(cal.image,sizeof cal.image,k,preset,&p));
            assert(p.status==PXIeTomicOK && p.lowV<p.highV && p.bandMHz==band);
            assert((p.lowV>0)==(whole(c)>0) && (p.highV>0)==(whole(c)>0));
            if (emit) printf("%u %u %u %u %d %u %u %u %.17g %.17g %.17g %.17g\n",
                  span,k,c.input,c.rising,whole(c),p.offsetDAC,p.lowDAC,p.highDAC,
                  p.actualOffset,p.actualRange,p.lowV,p.highV);
        }
    }
    assert(!pxieSenseGridKey(PXIeSenseGridCount) && !pxieSenseGridKey(UINT32_MAX));
    unsigned accepted=0;
    for(unsigned k=0;k<=65535;++k) {
        if (pxieSenseKeyValid(k,PXIeStampAPI)) ++accepted;
        assert(pxieSenseKeyValid(k,PXIeSenseGridAPI-1)==(k>=1 && k<=32));
    }
    assert(accepted==248 && count==(wide?1488:minimum?192:small?1512:2976));
}

static void inner(const AnalogCal &cal,bool emit) {
    unsigned count=0;
    for(unsigned band:{20u,175u,300u}) for(unsigned mv:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u}) {
        const auto preset=pxieTomicLivePreset(mv,band);
        for (unsigned id=PXIeSenseGridCount;id<PXIeInputGridCount;++id) {
            const auto k=pxieInputGridKey(id);
            PXIeSenseChoice c{};
            PXIeTomicPlan p{};
            const auto step=(k-512)/8;
            assert(!pxieSensePlanForPreset(cal.image,sizeof cal.image,k,preset,&p));
            assert(!pxieInputKeyValid(k,PXIeInputCenterAPI-1));
            const bool exact=(step*mv)%200==0;
            assert(pxieInputChoice(k,mv,&c)==exact);
            assert(pxieInputPlanForPreset(cal.image,sizeof cal.image,k,preset,&p)==exact);
            if (!exact) continue;
            assert(c.input==k%2 && c.rising==((k&2)==0) && whole(c)==(k&4 ? -1:1)*int(step*mv/200));
            assert(p.status==PXIeTomicOK && p.lowV<p.highV && p.bandMHz==band);
            assert(whole(c) || (c.rising ? p.lowV<0:p.highV>0));
            if (emit) printf("%u %u %u %u %d %u %u %u %.17g %.17g %.17g %.17g\n",
                  mv,k,c.input,c.rising,whole(c),p.offsetDAC,p.lowDAC,p.highDAC,
                  p.actualOffset,p.actualRange,p.lowV,p.highV);
            ++count;
        }
    }
    assert(count==3840 && !pxieInputGridKey(UINT32_MAX));
}
// Run the Mac request decoder against a saved real calibration image.
// Include both the numeric plan and the relay sequence in each row.
static void coupled(const AnalogCal &cal,bool loaded=false) {
    unsigned rows=0;
    for(unsigned band:{20u,175u,300u})
        for(unsigned mv:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u}) {
            const auto preset=pxieTomicLivePreset(mv,band);
            for(unsigned id=0;id<PXIeInputGridCount;++id) for(unsigned option=loaded?4:1;option<(loaded?16u:4u);++option) {
                const uint32_t key=pxieInputGridKey(id)|(option<<24);
                const uint32_t ac=option&3,term=option>>2;
                assert(!pxieInputKeyValid(key|(1ull<<28),PXIeStampAPI));
                assert(!pxieInputKeyValid(key|(1ull<<32),PXIeStampAPI));
                assert(bool(pxieInputKeyValid(key,PXIeInputLoadAPI-1))==!loaded);
                PXIeSenseChoice choice{};
                PXIeTomicPlan p{};
                bool ok=pxieInputChoice(key,mv,&choice);
                assert(!pxieSensePlanForPreset(cal.image,sizeof cal.image,key,preset,&p));
                if (ok!=bool(pxieInputPlanForPreset(cal.image,sizeof cal.image,key,preset,&p))) {
                    std::fprintf(stderr,"combination %u / %u / %x failed\n",mv,band,key);
                    assert(false);
                }
                if (loaded && mv>5000) assert(!ok);
                if(!ok) continue;
                printf("%u %u %u %u %u %d %u %u %u %u %.17g %.17g %.17g %.17g\n",
                       mv,band,key,choice.input,choice.rising,whole(choice),p.offsetDAC,p.lowDAC,p.highDAC,
                       pxieTomicHeldProof(mv,ac,term),p.actualOffset,p.actualRange,p.lowV,p.highV);
                ++rows;
            }
        }
    assert(rows==(loaded?76464:30024));
}
// Exercise every threshold at every nonzero source position. Include
// both channels and both 50-ohm calibration rows. For the NI cross-check
// emit the zero crossing and the outermost whole-mV edge on either side.
static void positioned(const AnalogCal &cal,bool emit) {
    unsigned checked=0,blocked=0,rows=0;
    for (uint32_t t=0;t<=255;++t) {
        const uint32_t key=512|(t<<16);
        assert(bool(pxieInputKeyValid(key,PXIeStampAPI))==(!t || (t>=128 && t<=208 && t!=168)));
        if (t) assert(!pxieInputKeyValid(key,PXIeInputPositionAPI-1));
    }
    for (unsigned band:{20u,175u,300u}) for (unsigned mv:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u}) {
        const auto preset=pxieTomicLivePreset(mv,band);
        for (int step=-4;step<=4;++step) if (step) {
            for (unsigned id=0;id<PXIeInputGridCount;++id) {
                const auto token=pxieInputGridKey(id);
                PXIeSenseChoice x{};
                if (!pxieInputChoice(token,mv,&x)) continue;
                const unsigned i=x.input;
                const int next=step==4 ? -4:step+1;
                for (unsigned z=0;z<(mv<=5000?3u:1u);++z) {
                    const unsigned ac=(z==2 || (!z && step%2) ? 1u<<i:0)|(step<0 ? 2u>>i:0);
                    const unsigned term=(z ? 1u<<i:0)|(mv<5000 && x.rising ? 2u>>i:0);
                    const auto pos=pxieTomicCoupledKey(preset,i ? next:step,i ? step:next,ac);
                    const uint32_t key=(pos&0x3ff0000u)|(term<<26)|token;
                    PXIeTomicPlan p{};
                    PXIeSenseChoice y{};
                    const int margin=32*whole(x)-step*int(mv);
                    const bool accept=!(z && mv==5000) && margin>=-8*int(mv) && margin<=8*int(mv);
                    assert(!pxieInputKeyValid(key,PXIeInputPositionAPI-1) && !pxieSenseKeyValid(key,PXIeStampAPI));
                    assert(accept==bool(pxieInputChoice(key,mv,&y)));
                    const bool ok=pxieInputPlanForPreset(cal.image,sizeof cal.image,key,preset,&p);
                    if (ok!=accept) {
                        std::fprintf(stderr,"position %u %u %x step %d, level %d, expected %d\n",
                                     mv,band,key,step,whole(x),accept);
                        assert(false);
                    }
                    if (!accept) {++blocked;continue;}
                    assert(y.input==i && y.rising==x.rising && whole(y)==whole(x));
                    ++checked;
                    const int edge=step<0 ? -1:1;
                    const int peak=mv==50 ? 12:int(mv)/4;
                    const int floor=(8-edge*step)*int(mv)/32;
                    if (whole(x) && whole(x)!=edge*peak && whole(x)!=-edge*floor) continue;
                    ++rows;
                    if (emit) printf("%u %u %u %u %u %d %u %u %u %u %.17g %.17g %.17g %.17g\n",
                           mv,band,key,i,x.rising,whole(x),p.offsetDAC,p.lowDAC,p.highDAC,
                           pxieTomicHeldProof(mv,ac,term),p.actualOffset,p.actualRange,p.lowV,p.highV);
                }
            }
        }
    }
    if (!emit) printf("Positioned input: %u calibrated settings, %u blocked, %u reference rows\n",checked,blocked,rows);
}
static void hysteresis(const AnalogCal &cal,bool emit) {
    unsigned samples=0,checked=0,blocked=0;
    for (unsigned raw=0;raw<=65535;++raw) {
        const auto token=raw&PXIeInputLevelMask;
        const bool level=pxieInputKeyValid(token,PXIeStampAPI);
        const bool extended=(raw>>12)==14 && token>=8 && token<=807 && (token&56);
        const unsigned n=(raw/4096%4)*128+token/8;
        const bool record=(raw>>14)==2 && n<500 && n%5;
        assert(bool(pxieInputKeyValid(raw,PXIeStampAPI))==((level && raw<4096) || extended || record));
        assert(bool(pxieInputKeyValid(raw,PXIeRecordLevelAPI-1))==((level && raw<4096) || extended));
        assert(bool(pxieInputKeyValid(raw,PXIeFineInputAPI-1))==(level && raw<4096));
        assert(bool(pxieInputKeyValid(raw,PXIeInputHysteresisAPI-1))==(level && raw<1024));
    }
    for (unsigned band:{20u,175u,300u}) for (unsigned mv:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u}) {
        const auto preset=pxieTomicLivePreset(mv,band);
        for (unsigned id=0;id<PXIeInputGridCount;++id) {
            const auto k=pxieInputGridKey(id);
            PXIeSenseChoice choice{};
            if (!pxieInputChoice(k,mv,&choice)) continue;
            const unsigned i=choice.input;
            for (int step=-4;step<=4;++step) for (unsigned z=0;z<(mv<=5000?3u:1u);++z) {
                if (step && mv==5000 && z) continue;
                const unsigned ac=z==2 ? 1u<<i:0;
                const unsigned term=z ? 1u<<i:0;
                const auto pos=pxieTomicManualKey(preset,i?0:step,i?step:0,ac,term);
                assert(pos);
                const unsigned base=(pos&0xfff0000u)|k;
                PXIeTomicPlan ref{};
                if (!pxieInputChoice(base,mv,&choice)) continue;
                assert(pxieInputPlanForPreset(cal.image,sizeof cal.image,base,preset,&ref));
                unsigned prior=0;
                for (unsigned code=1;code<=3;++code) {
                    const unsigned key=base|(code<<10);
                    assert(pxieInputHysteresisPercent(key)==(code==1?1u:code==2?5u:10u));
                    PXIeSenseChoice y{};
                    PXIeTomicPlan p{};
                    assert(!pxieInputKeyValid(key,PXIeInputHysteresisAPI-1));
                    assert(!pxieSensePlanForPreset(cal.image,sizeof cal.image,key,preset,&p));
                    const int delta=(choice.rising?-1:1)*int(pxieInputHysteresisPercent(key))*int(mv);
                    const double threshold=double(whole(choice))+delta/100.;
                    const double relative=threshold-step*int(mv)/32.;
                    const bool allowed=threshold>=-0.275*mv && threshold<=mv*0.275 &&
                                       relative>=-0.275*mv && relative<=mv*0.275;
                    if (!allowed) {
                        assert(!pxieInputChoice(key,mv,&y));
                        assert(!pxieInputPlanForPreset(cal.image,sizeof cal.image,key,preset,&p));
                        ++blocked;
                        continue;
                    }
                    assert(pxieInputChoice(key,mv,&y));
                    assert(y.input==i && y.rising==choice.rising && whole(y)==whole(choice));
                    if (!pxieInputPlanForPreset(cal.image,sizeof cal.image,key,preset,&p)) {
                        fprintf(stderr,"hysteresis %u %u %x %d %u %d\n",mv,band,key,step,z,whole(y));
                        assert(false);
                    }
                    assert(p.offsetDAC==ref.offsetDAC && p.actualRange==ref.actualRange);
                    const unsigned active=y.rising?p.highDAC:p.lowDAC,opposite=y.rising?p.lowDAC:p.highDAC;
                    assert(active==(y.rising?ref.highDAC:ref.lowDAC));
                    assert(!prior || (y.rising?opposite<prior:opposite>prior));
                    prior=opposite;
                    ++checked;
                    if (step && step!=-4 && step!=4) continue;
                    const int peak=mv==50?12:int(mv)/4;
                    if (whole(y)!=0 && whole(y)!=peak && whole(y)!=-peak) continue;
                    if (emit) printf("%u %u %u %u %u %d %u %u %u %u %.17g %.17g %.17g %.17g\n",
                          mv,band,key,i,y.rising,whole(y),p.offsetDAC,p.lowDAC,p.highDAC,
                          pxieTomicHeldProof(mv,ac,term),p.actualOffset,p.actualRange,p.lowV,p.highV);
                    ++samples;
                }
            }
        }
    }
    if (!emit) printf("Hardware hysteresis: %u rearm levels, %u blocked and %u reference rows\n",checked,blocked,samples);
}
// Check every ordered asymmetric pair with both comparator routes. The
// independent replay selects calibration rows from the two printed spans.
static void separate(const AnalogCal &cal,bool emit) {
    constexpr unsigned spans[]={50,100,200,500,1000,2000,5000,10000,20000,50000};
    constexpr unsigned bands[]={20,175,300};
    unsigned count=0;
    for (unsigned x=0;x<30;++x) for (unsigned y=0;y<30;++y) {
        if (x==y) continue;
        const auto a=spans[x%10],b=spans[y%10],f=bands[x/10],g=bands[y/10];
        const auto key=pxieTomicSweepKey(pxieTomicLivePreset(a,f),pxieTomicLivePreset(b,g),PXIeStampAPI);
        for (unsigned i=0;i<2;++i) {
            const auto ac=(x+y*3+2*i)%4;
            const auto term=(a<=5000 ? (x+y+i)%2:0)+(b<=5000 ? 2*((x/2+y+i)%2):0);
            const int u=(a==5000 && (term&1)) ? 0:int((x+2*y+i)%9)-4;
            const int v=(b==5000 && (term&2)) ? 0:int((2*x+y+i)%9)-4;
            const auto held=pxieTomicRingKey(key,u,v,ac,term);
            const auto request=(held&0xfff0000u)|(((3*x+y+i)%4)<<10)|544u|i|
                               (((x+2*y+i)%2)<<1)|(((x/2+y+i)%2)<<2);
            PXIeTomicPlan p{};
            PXIeTomicPosition pos{};
            PXIeSenseChoice c{};
            PXIeTomicPreset cfg{};
            assert(held && pxieInputFromSweep(request,key,PXIeStampAPI,&c,&pos,&cfg));
            assert(cfg.rangeMV==(i ? b:a) && cfg.bandMHz==(i ? g:f) && c.input==i);
            assert(pxieInputPlanForPreset(cal.image,sizeof cal.image,request,key,&p));
            if (emit) printf("%u %u %u %u %u %d %u %u %u %u %.17g %.17g %.17g %.17g %u %u\n",
                  a,f,request,i,c.rising,whole(c),p.offsetDAC,p.lowDAC,p.highDAC,
                  pxieTomicSweepProof(key,PXIeStampAPI,ac,term),p.actualOffset,p.actualRange,p.lowV,p.highV,b,g);
            ++count;
        }
    }
    assert(count==1740);
}

int main(int argc,char **argv) {
    auto cal=tableFixture();
    const bool grid=argc==2 && std::strcmp(argv[1],"--grid")==0;
    const bool small=argc==2 && std::strcmp(argv[1],"--small")==0;
    const bool minimum=argc==2 && std::strcmp(argv[1],"--50mv")==0;
    const bool wide=argc==2 && std::strcmp(argv[1],"--wide")==0;
    const bool near=argc==2 && std::strcmp(argv[1],"--near")==0;
    const bool ac=argc==2 && std::strcmp(argv[1],"--coupling")==0;
    const bool loaded=argc==2 && std::strcmp(argv[1],"--load")==0;
    const bool shift=argc==2 && std::strcmp(argv[1],"--position")==0;
    const bool widths=argc==2 && std::strcmp(argv[1],"--hysteresis")==0;
    const bool split=argc==2 && std::strcmp(argv[1],"--mixed")==0;
    if (split || widths || shift || loaded || ac || near || wide || minimum || grid || small || (argc==2 && std::strcmp(argv[1],"--image")==0)) {
        assert(std::fread(cal.image,1,sizeof cal.image,stdin)==sizeof cal.image);
        assert(std::getc(stdin)==EOF && !std::ferror(stdin));
        for (auto area:topaz::calibration::sections) {
            uint16_t sum=0;
            for (auto i=area.begin;i<area.end;++i) sum+=cal.image[i];
            cal.image[area.checksum]=uint8_t(sum);
            cal.image[area.checksum+1]=uint8_t(sum>>8);
        }
        cal.uniform=cal.matched=0;
        cal.check();
        assert(cal.ok());
        if (split) separate(cal,true);
        else if (widths) hysteresis(cal,true);
        else if (shift) positioned(cal,true);
        else if (ac || loaded) coupled(cal,loaded);
        else if (near) inner(cal,true);
        else if (wide || minimum || grid || small) fine(cal,true,small,minimum,wide);
        else verify(cal,true);
        return 0;
    }
    assert(argc==1);
    PXIeTomicPlan p{};
    PXIeSenseChoice x{};
    assert(!pxieSensePlan(nullptr,sizeof cal.image,1,1000,&p));
    assert(!pxieSensePlan(cal.image,1,1,1000,&p));
    assert(!pxieSensePlan(cal.image,sizeof cal.image,1,1000,nullptr));
    assert(!pxieSenseChoice(1,1000,nullptr));
    for (uint64_t bad:{0ull,33ull,0x100000001ull,~0ull}) {
        assert(!pxieSenseChoice(bad,1000,&x));
        assert(!pxieSensePlan(cal.image,sizeof cal.image,bad,1000,&p));
    }
    for (unsigned bad:{0u,49u,51u,999u,1001u,20001u,0x3001u,0x3002u,~0u})
        assert(!pxieSensePlan(cal.image,sizeof cal.image,1,bad,&p));
    verify(cal,false);
    fine(withBands(cal),false);
    fine(withBands(cal),false,true);
    fine(withBands(cal),false,false,true);
    fine(withBands(cal),false,false,false,true);
    inner(withBands(cal),false);
    positioned(terminatedBands(withBands(cal)),false);
    hysteresis(terminatedBands(withBands(cal)),false);
    separate(terminatedBands(withBands(cal)),false);
    puts("Passive receiver: 3840 inner levels, 6168 threshold and bandwidth choices, bounds and 896 damaged calibration fields checked");
}
