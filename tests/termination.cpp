// Exercise the actual serial sender with no PCI bindings. Optional stdout
// rows are consumed by tools/trace_termination.py in its private emulator.
#include "manual_bus.hpp"
#include "band_fixture.hpp"
#include "trim_bus.hpp"
#include <array>

namespace {
struct Shadow {
    std::vector<std::pair<uint32_t,uint32_t>> writes;
    unsigned polls=0,badPoll=0,dropped=0;
    uint64_t duration=0;
    void ConfigurationRead16(unsigned reg,uint16_t *v) {
        assert(reg==4);
        *v=2;
    }
    bool available() const {return true;}
    bool fail(analog::Error) {++dropped;return false;}
    bool get(uint32_t addr,uint32_t &v) {
        switch(addr) {
            case 0:v=0xc0107ad0;break;
            case 0x10ac:v=0x76d01093;break;
            case 0x448:v=32;break;
            case 0x20000:v=0x4f68696f;break;
            case 0x20010:v=0x728;break;
            case 0x20e00:v=PXIeClockControl;break;
            case 0x20e04:v=0x10211;break;
            case 0x20e08:v=0x80000440;break;
            case 0x20e14:v=0;break;
            case 0x20100:v=0x8e0;break;
            case 0x2024c:v=16;break;
            default:assert(false);
        }
        return true;
    }
    unsigned readyPolls=0;
    bool waitFor(uint32_t a,uint32_t m,uint32_t want,uint32_t &v,unsigned &count,analog::Error code) {
        assert(a==0x20e58 && m==1 && want==1);
        v=1;
        ++count;
        return ++polls!=badPoll || fail(code);
    }
    bool put(uint32_t a,uint32_t v) {
        assert(!dropped && (a==0x20e60 || a==0x20e5c || a==0x20e54));
        writes.emplace_back(a,v);
        return true;
    }
    uint64_t nowUS() const {return duration;}
    void delayUS(unsigned us) {duration+=us;writes.emplace_back(0,us);}
    Shadow &timer=*this;
    Shadow &r=*this;
    Shadow *pci=this;
};

unsigned run(const analog::Profile &p,unsigned token,unsigned fail,bool emit) {
    Shadow s;
    s.badPoll=fail;
    analog::Serial<Shadow> serial{s};
    bool started=serial.selectNormal() && serial.enable(p);
    const unsigned armed=serial.writes;
    bool ok=started && serial.restoreSource() && serial.release();
    if (fail) {
        assert(!ok && s.dropped==1 && serial.uncertain && s.polls==fail);
        assert(!serial.release() && s.polls==fail);
        return 0;
    }
    assert(ok && !s.dropped && s.polls==2*serial.commands && !serial.touched);
    assert(serial.spent==s.duration && p.fixedAccounting(armed,serial.writes,serial.commands,serial.spent));
    assert(!p.fixedAccounting(armed+1,serial.writes,serial.commands,serial.spent));
    assert(!p.fixedAccounting(armed,serial.writes-1,serial.commands,serial.spent));
    assert(!p.fixedAccounting(armed,serial.writes,serial.commands-1,serial.spent));
    assert(!p.fixedAccounting(armed,serial.writes,serial.commands,serial.spent+600));
    const unsigned proof=serial.latchProof();
    assert(proof==pxieTomicSweepProof(p.key(),PXIeStampAPI,p.acMask,p.loadMask) && proof<=0xffff);
    for (unsigned i=0;i<serial.latchCount;++i) {
        serial.latchLog^=1u<<(4*i);
        assert(serial.latchProof()!=proof);
        serial.latchLog^=1u<<(4*i);
    }
    if (emit) {
        std::printf("%u %u %u %u %u %u %u %u %u %u %u %u",p.rangeMV,p.bandMHz,token,
            p.bias[0][0],p.bias[1][0],p.cap[0],p.cap[1],proof,armed,serial.writes,serial.commands,serial.spent);
        for (auto item:s.writes) std::printf(" %u %u",item.first,item.second);
        std::putchar('\n');
    }
    return s.polls;
}
}

int main(int argc,char **argv) {
    const bool split=argc==2 && std::strcmp(argv[1],"--mixed")==0;
    const bool replay=split || (argc==2 && std::strcmp(argv[1],"--saved")==0);
    assert(argc==1 || replay);
    auto cal=terminatedBands(withBands(fixture()));
    if (!replay) {
        auto chip=std::make_unique<Chip>();
        (void)exercise(*chip,cal,true);
    }
    if (replay) {
        assert(std::fread(cal.image,1,sizeof cal.image,stdin)==sizeof cal.image);
        assert(std::getc(stdin)==EOF && !std::ferror(stdin));
        for (auto area:topaz::calibration::sections) {
            uint16_t sum=0;
            for(unsigned i=area.begin;i<area.end;++i) sum+=cal.image[i];
            // The archived image has separate checksums. Never modify
            // numeric fields or supply this reconstructed model to a board.
            cal.image[area.checksum]=uint8_t(sum);
            cal.image[area.checksum+1]=uint8_t(sum>>8);
        }
        resealModel(cal);
    }
    unsigned valid=0,rejected=0,interrupts=0;
    if (split) {
        for (unsigned x=0;x<30;++x) for (unsigned y=0;y<30;++y) if (x!=y) {
            const auto sweep=pxieTomicSweepKey(pxieTomicPresetAt(x),pxieTomicPresetAt(y),PXIeStampAPI);
            analog::Profile initial{};
            assert(initial.resolveSweep(cal,sweep));
            for (unsigned ac=0;ac<=3;++ac) for (unsigned term=1;term<=3;++term) {
                const int a=x%10==6 ? 0:int(y%9)-4;
                const int b=y%10==6 ? 0:int(x%9)-4;
                const auto key=pxieTomicRingKey(sweep,a,b,ac,term);
                if (((term&1) && x%10>6) || ((term&2) && y%10>6)) {
                    assert(!key);
                    ++rejected;
                    continue;
                }
                auto p=initial;
                assert(key && p.heldPosition(cal,key));
                assert(run(p,key,0,true)>0);
                ++valid;
            }
        }
        assert(valid==6552 && rejected==3888);
        std::fprintf(stderr,"Mixed termination: %u valid settings, %u unsupported\n",valid,rejected);
        return 0;
    }
    for(unsigned mv:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u})
        for(unsigned band:{20u,175u,300u}) {
            const uint32_t preset=pxieTomicLivePreset(mv,band);
            analog::Profile high{};
            assert(high.resolve(cal,true,preset));
            for (unsigned term=1;term<=3;++term) for (unsigned ac=0;ac<=3;++ac)
                for (int a=-4;a<=4;++a) for (int b=-4;b<=4;++b) {
                    const unsigned token=pxieTomicCoupledKey(preset,a,b,ac)|(term<<26);
                    const bool legal=mv<=2000 || (mv==5000 && !((term&1)&&a) && !((term&2)&&b));
                    PXIeTomicPosition x{};
                    assert(!pxieTomicPosition(token,PXIeStampAPI,&x));
                    assert(!pxieTomicManualPosition(token,PXIeTerminationAPI-1,&x));
                    assert(!pxieTomicManualPosition(token|(1u<<28),PXIeStampAPI,&x));
                    assert(!pxieTomicManualPosition(token|(1ull<<32),PXIeStampAPI,&x));
                    assert(!pxieTomicManualPosition(token,PXIeStampAPI,nullptr));
                    assert(!!pxieTomicManualPosition(token,PXIeStampAPI,&x)==legal);
                    assert(pxieTomicManualKey(preset,a,b,ac,term)==(legal ? token:0));
                    assert(manual::matches(token,preset,true,false)==legal);
                    auto p=high;
                    if (!legal) {
                        assert(!p.heldPosition(cal,token) && p.sameInputs(high));
                        ++rejected;
                        continue;
                    }
                    assert(x.loadMask==term && x.acMask==ac && x.first==a && x.second==b);
                    assert(p.heldPosition(cal,token) && !p.sameInputs(high));
                    const bool sample=(!a && !b) || (a==-4 && b==3) || (a==2 && b==-1);
                    const unsigned polls=run(p,token,0,replay && sample);
                    if (!a && !b && !replay && band==20 && (mv==50 || mv==2000 || mv==5000))
                        for (unsigned i=1;i<=polls;++i) {
                            run(p,token,i,false);
                            ++interrupts;
                        }
                    ++valid;
                }
        }
    assert(valid==17724 && valid+rejected==29160);
    std::fprintf(stderr,"Local termination: %u valid settings, %u unsupported and %u interrupted serial cycles\n",valid,rejected,interrupts);
}
