// No I/O to a device. Stdin is the redacted numeric calibration image.
#include "edge_bus.hpp"
#include <cstdio>
#include <cstring>

int main(int argc,char **argv) {
    const bool small=argc==2 && std::strcmp(argv[1],"--small-positions")==0;
    const bool minimum=argc==2 && std::strcmp(argv[1],"--50mv-positions")==0;
    const bool wide=argc==2 && std::strcmp(argv[1],"--wide-positions")==0;
    const bool positions=wide || minimum || small || (argc==2 && std::strcmp(argv[1],"--positions")==0);
    const bool pilot=argc==2 && std::strcmp(argv[1],"--pilot-return")==0;
    assert(positions || pilot || argc==1);
    auto cal=tableFixture();
    assert(std::fread(cal.image,1,sizeof cal.image,stdin)==sizeof cal.image);
    assert(std::getc(stdin)==EOF && !std::ferror(stdin));
    // An archived numeric image excludes the checksum and identity blocks.
    // Python checks the actual archive fields before passing each image.
    for (auto area:topaz::calibration::sections) {
        uint16_t sum=0;
        for (auto i=area.begin;i<area.end;++i) sum+=cal.image[i];
        cal.image[area.checksum]=uint8_t(sum);
        cal.image[area.checksum+1]=uint8_t(sum>>8);
    }
    cal.uniform=cal.matched=0;
    cal.check();
    assert(cal.ok());
    if (pilot) {
        PXIeTomicPlan plan{};
        assert(!pxieTomicPilotPlan(cal.image,sizeof cal.image,PXIePilotReturnAPI-1,&plan));
        assert(!pxieTomicPilotPlan(cal.image,sizeof cal.image-1,PXIeStampAPI,&plan));
        assert(pxieTomicPilotPlan(cal.image,sizeof cal.image,PXIeStampAPI,&plan));
        analog::FullEdge edge{};
        edge.rising=true;
        edge.channel=1;
        edge.selection=34;
        assert(edge.profile.resolve(cal,true,PXIeWidePilotFront));
        assert(edge.planReverse(cal,true));
        auto &b=edge.profile.bias[1];
        std::printf("%u %u %u %u %u %u %u %u\n",plan.lowDAC,plan.highDAC,b[analog::center],
                    b[analog::up],edge.reverse[0],edge.reverse[1],edge.reverse[2],b[analog::down]);
        edge.rising=false;
        assert(!edge.planReverse(cal,true));
        edge.rising=true;
        edge.selection=33;
        assert(!edge.planReverse(cal,true));
        return 0;
    }
    for (unsigned mv:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u}) {
        if (positions && wide!=(mv>=20000)) continue;
        if (positions && (minimum ? mv!=50:mv==50 || (mv<1000)!=small)) continue;
        if (positions) {
            for (unsigned band:{20u,175u,300u}) {
                const auto key=pxieTomicLivePreset(mv,band);
                analog::Profile original{};
                assert(original.resolve(cal,true,key));
                for(int a=-4;a<=4;++a) for(int b=-4;b<=4;++b) {
                    auto p=original;
                    const auto request=pxieTomicPositionKey(key,a,b);
                    assert(request && p.position(cal,request));
                    std::printf("%u %u %d %d %u %u %u %u %u\n",mv,band,a,b,request,
                                p.bias[0][analog::center],p.bias[1][analog::center],p.cap[0],p.cap[1]);
                }
            }
            continue;
        }
        analog::Profile settings{};
        assert(settings.resolve(cal,true,pxieTomicLivePreset(mv,20)));
        const uint64_t expected=mv==50 ? 0x10511f56dcull:mv==100 ? 0x10431f56dcull:mv==200 ? 0x8491f56dcull:
                                mv==500 ? 0x4511f56dcull:mv==1000 ? 0x4431f56dcull:mv==2000 ? 0x8491f56deull:
                                mv==5000 ? 0x4511f56deull:mv==10000 ? 0x4431f56deull:
                                mv==20000 ? 0x8491fd6ddull:0x4511fd6ddull;
        assert(settings.word()==expected);
        for (unsigned key=1;key<=68;++key) {
            analog::FullEdge e{};
            PXIeTomicEdgeChoice choice{};
            PXIeTomicPlan plan{};
            assert(pxieTomicEdgeChoice(key,&choice));
            const auto limit=pxieTomicInternalLimitMV(mv);
            if (choice.levelMV < -limit || choice.levelMV > limit) {
                assert(!pxieTomicEdgePlanForRange(cal.image,sizeof cal.image,key,20,mv,&plan));
                continue;
            }
            e.channel=choice.input;
            e.rising=choice.rising;
            assert(e.profile.resolve(cal,e.rising,settings.key()) && e.profile.sameInputs(settings));
            assert(e.planReverse(cal));
            assert(pxieTomicEdgePlanForRange(cal.image,sizeof cal.image,key,20,mv,&plan));
            auto bias=settings.bias[e.channel];
            assert(bias[0]==plan.offsetDAC);
            std::printf("%u %u %u %u %u %u %u %u %u %u %u\n",mv,key,settings.cap[e.channel],
                        bias[0],bias[1],bias[2],plan.lowDAC,plan.highDAC,
                        e.reverse[0],e.reverse[1],e.reverse[2]);
        }
    }
}
