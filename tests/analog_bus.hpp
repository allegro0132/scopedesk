#pragma once
#include "record_bus.hpp"
#include "../Driver/Topaz/TopazAnalog.hpp"
#include <utility>
namespace analog=topaz::analog;
using AnalogCal=topaz::calibration::Result;

static AnalogCal tableFixture(unsigned lo=80,unsigned hi=180) {
    AnalogCal cal;
    cal.offset=0x4000;
    cal.count=sizeof cal.image;
    cal.changes=8;
    cal.restoredPage=cal.restoredPCI=true;
    cal.error=topaz::calibration::Error::none;
    auto put=[&](unsigned off,auto x) {
        static_assert(sizeof(x)==4);
        std::memcpy(&cal.image[off],&x,4);
    };
    put(8040,hi); put(8044,lo);
    // Unique signed field-1 values distinguish source and edge in replay.
    put(8048,12.e-9f); put(8052,-303.e-9f);
    put(8056,821.e-9f); put(8060,-13.e-9f);
    for (unsigned i=0;i<2;++i) for (unsigned edge=0;edge<2;++edge) {
        PXIeTomicKeys k{};
        // The wideband profile has a different calibration. A mistaken
        // default filter must fail the v98 report checks.
        for (unsigned span : {50u,100u,200u,500u}) {
            assert(pxieTomicKeys(i,1000000,0,20,span,edge,&k)==PXIeTomicOK);
            put(k.zero,0.f); put(k.range,float(span/1000.));
            put(k.mid,32723u+i*53); put(k.slope,48000.f-i*80.f);
        }
        put(700+12*i,0x3333u+i);
        for (unsigned span : {20000u,50000u}) {
            assert(pxieTomicKeys(i,1000000,0,20,span,edge,&k)==PXIeTomicOK);
            put(k.zero,0.f); put(k.range,float(span/1000u));
            put(k.mid,31703u+i*115); put(k.slope,535.f-i*3.f);
        }
        for (unsigned span : {2000u,5000u}) {
            assert(pxieTomicKeys(i,1000000,0,20,span,edge,&k)==PXIeTomicOK);
            put(k.zero,0.f); put(k.range,float(span/1000u));
            put(k.mid,32693u+i*45); put(k.slope,5200.f-i*10.f);
        }
        assert(pxieTomicKeys(i,1000000,0,20,10000,edge,&k)==PXIeTomicOK);
        // Even with zero trigger level and perfect slopes, the range
        // switch must select a distinct capacitor row.
        put(696+12*i,0x2222u+i);
        put(k.zero,0.f); put(k.range,10.f);
        put(k.mid,32693u+i*45); put(k.slope,5200.f-i*10.f);
        assert(pxieTomicKeys(i,1000000,0,0,1000,edge,&k)==PXIeTomicOK);
        put(k.zero,0.f); put(k.range,1.0625f); put(k.mid,32933u+i*45);
        assert(pxieTomicKeys(i,1000000,0,20,1000,edge,&k)==PXIeTomicOK);
        put(k.zero,0.f); put(k.range,1.f);
        put(k.mid,32733u+i*45); put(k.slope,48000.f-i*80.f);
        put(k.lowMid,2051u+i+edge); put(k.highMid,2037u+i+edge);
        put(k.lowSlope,2700.f); put(k.highSlope,2780.f);
    }
    for (auto a:topaz::calibration::sections) {
        uint32_t sum=0;
        for (auto i=a.begin;i<a.end;++i) sum+=cal.image[i];
        cal.image[a.checksum]=uint8_t(sum);
        cal.image[a.checksum+1]=uint8_t(sum>>8);
    }
    cal.check();
    assert(cal.ok());
    return cal;
}

// Synthetic one-channel factory rows beside the resident row: ADC trims for
// modes 8 and 10 with their fixed reference core, and the input cells four
// paths ahead of the two-input cells. skip leaves one input unadjusted.
static inline void oneChannelRows(AnalogCal &cal,unsigned skip=0) {
    const auto put=[&](unsigned at,auto v){
        static_assert(sizeof v==4);
        std::memcpy(&cal.image[at],&v,4);
    };
    for (unsigned row=0;row<2;++row) for (unsigned i=0;i<4;++i) {
        const bool blank=skip==row+1,reference=i==(row ? 2u:0u);
        const unsigned at=17984+32*row+4*i;
        put(at,blank ? 512u:440u+row*50+7*i);
        put(at+96,blank || reference ? 512u:530u+row*9+i);
        put(at+192,blank || reference ? 512u:470u+row*11+i);
    }
    for (unsigned input=0;input<2;++input) for (unsigned mhz:{20u,175u,0u}) {
        PXIeTomicKeys k{};
        assert(pxieTomicKeys(input,1000000,0,mhz,1000,0,&k)==PXIeTomicOK);
        const float range=pxieTomicF32(cal.image,k.range),zero=pxieTomicF32(cal.image,k.zero);
        put(k.range-528,range*(1.0025f+input*.001f));
        put(k.zero-528,zero+(input ? -.0065f:.00125f));
        put(k.mid-528,pxieTomicU32(cal.image,k.mid));
    }
    for (auto a:topaz::calibration::sections) {
        uint16_t sum=0;
        for (unsigned j=a.begin;j<a.end;++j) sum+=cal.image[j];
        cal.image[a.checksum]=uint8_t(sum);
        cal.image[a.checksum+1]=uint8_t(sum>>8);
    }
    cal.uniform=cal.matched=0;
    cal.check();
    assert(cal.ok());
}

// Rewrite only synthetic, already redacted numeric sections. Distinct
// sentinels in adjacent range keys detect swapped channel and range indices.
static inline AnalogCal withCaps(AnalogCal cal,unsigned mask,unsigned a,unsigned b) {
    auto writeWord=[&](unsigned off,uint32_t code) { std::memcpy(&cal.image[off],&code,4); };
    for (unsigned i=0;i<2;++i) {
        PXIeTomicKeys k{};
        assert(pxieTomicKeys(i,1000000,0,20,1000,1,&k)==PXIeTomicOK);
        if (mask&(1u<<i)) writeWord(k.mid,32768);
        writeWord(692+12*i,i ? b:a);
        writeWord(696+12*i,0x2222+i);
        writeWord(700+12*i,0x3333+i);
    }
    for (unsigned section:{3u,5u}) {
        const auto &s=topaz::calibration::sections[section];
        uint16_t sum=0;
        for (unsigned i=s.begin;i<s.end;++i) sum+=cal.image[i];
        cal.expected[section]=cal.actual[section]=sum;
    }
    return cal;
}

// Independent virtual serial receiver. Decode the actual high word
// as well as the low 32 bits. The idle slot always uses the cold word.
static inline uint64_t trialWord(unsigned span,unsigned band=20) {
    assert(span==50 || span==100 || span==200 || span==500 || span==1000 || span==2000 || span==5000 || span==10000 || span==20000 || span==50000);
    assert(band==20 || band==175 || band==300);
    const uint64_t narrow=span==50 ? 0x10511f56dcull : span==100 ? 0x10431f56dcull : span==200 ? 0x8491f56dcull :
                           span==500 ? 0x4511f56dcull : span==1000 ? 0x4431f56dcull : span==2000 ? 0x8491f56deull :
                           span==5000 ? 0x4511f56deull : span==10000 ? 0x4431f56deull :
                           span==20000 ? 0x8491fd6ddull : 0x4511fd6ddull;
    return band==20 ? narrow:band==175 ? narrow+0x40000000:narrow-0x40000000;
}

// Optional second-card preset for end-to-end packet and file tests.
static inline unsigned fixtureSpan(const char *s) {
    if (!s || !std::strcmp(s,"10000")) return 10000;
    if (!std::strcmp(s,"2000")) return 2000;
    assert(!std::strcmp(s,"5000"));
    return 5000;
}

struct AnalogBus: RecordBus {
    using Op=std::pair<unsigned,unsigned>;
    std::vector<Op> wire;
    std::vector<uint32_t> relayStates;
    void checkHighZ(unsigned mask) const {
        assert(mask<=3);
        const uint32_t a=mask&1 ? 0:2,b=mask&2 ? 0:8;
        const std::vector<uint32_t> wanted={a,a|b,b,0};
        assert(relayStates==wanted && latch==0);
    }
    unsigned spanMV=1000,bandMHz=20,loadMask=0;
    unsigned span1MV=0,band1MHz=0;
    uint64_t terminationWord(unsigned i=0) const {
        return loadedWord(i && span1MV ? span1MV:spanMV,i && band1MHz ? band1MHz:bandMHz);
    }
    static uint64_t loadedWord(unsigned spanMV,unsigned bandMHz) {
        const uint64_t word=spanMV==50 ? 0x10101fd6ddull:spanMV==100 ? 0x10021fd6ddull:
            spanMV==200 ? 0x08081fd6ddull:spanMV==500 ? 0x04101fd6ddull:
            spanMV==2000 ? 0x04201fd6ddull:0x04021fd6ddull;
        return word|(bandMHz==20 ? 1ull<<30:bandMHz==175 ? 2ull<<30:0ull);
    }
    unsigned serialReads=0, failReady=0, clipped=0, slot=0, phase=0, sent=0;
    unsigned source=0x80, selectors=0, events=0, eventFault=0;
    unsigned noEdge=0, drift=0, decay=0, crossTalk=0, inverted=0, configFault=0, waitsCount=0;
    unsigned cap[2]{}, high=0, low=0, latch=0, patterns[2]{3,12}, codes[2]{32768,32768};
    unsigned lostAt=0, access=0, accessesAfterLost=0, faultSleep=0, offlineOnSleep=0;
    bool dropped=false, natural=false;
    AnalogBus() {
        blockMode=liveMode=true;
        reg(0x2024c)=2;
        reg(0x2160)=1; reg(0x2260)=2;
        reg(0x201f8)=0xc03;
    }
    void delayUS(unsigned us) {
        assert(cmd==2 && (us==500 || us==10000 || us==30000 || us==30650 || us==6650 || us==10650 || us==40650 || us==40600 || us==10600 || us==30600));
        wire.emplace_back(0,us);
        if (++waitsCount==offlineOnSleep) available=0;
        time+=us-(faultSleep==waitsCount);
    }
    void ConfigurationWrite16(unsigned a,uint16_t v) {
        assert(a==4 && (v==0 || v==2));
        if ((v && configFault==1) || (!v && configFault==2)) return;
        LinkBus::ConfigurationWrite16(a,v);
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        assert(cmd==2 && b==7);
        if (dropped) ++accessesAfterLost;
        if (dropped || ++access==lostAt) { *v=UINT32_MAX; dropped=true; return; }
        if (a==0x20e58 && ++serialReads==failReady) reg(a)=0;
        if (a==0x20170) {
            assert(slot<96 && phase>0 && phase<=7 && reg(0x2016c)==0x2000301 && (reg(0x20168)&2));
            const unsigned lane=(slot++)%4;
            int signedCode=int(lane)-3;
            if (phase==clipped) signedCode=511;
            if (phase==drift) signedCode+=18;
            for (unsigned i=0;i<2;++i) {
                const unsigned spanMV=i && span1MV ? span1MV:this->spanMV;
                const unsigned bandMHz=i && band1MHz ? band1MHz:this->bandMHz;
                unsigned mid=bandMHz==175?32590:bandMHz==300?32933:spanMV>1000?32693:32733;
                if (spanMV<1000 && bandMHz==20) mid=32723+i*8;
                if (spanMV>=20000 && bandMHz==20) mid=31703+i*70;
                int delta=int(codes[i])-int(mid+i*45);
                if (spanMV==50) delta*=2;
                int divisor=spanMV<=100 ? 5:spanMV==200 ? 9:spanMV==500 ? 23:
                            spanMV==2000 || spanMV==20000 ? 10 : spanMV==5000 || spanMV==50000 ? 25:47;
                if (patterns[i]&(1u<<lane)) signedCode+=delta/(inverted?-divisor:divisor);
                else if (crossTalk) signedCode+=delta/200;
            }
            *v=unsigned(signedCode)&1023;
            return;
        }
        LinkBus::MemoryRead32(b,a,v);
    }
    void serial(unsigned a,unsigned v) {
        wire.emplace_back(a,v);
        if (a==0x20e5c) low=v;
        else if (a==0x20e60) high=v;
        else {
            assert(a==0x20e54);
            ++sent;
            if (v==0x02520701) {
                assert(reg(0x2024c)==16 && (low==0x80 || (low==0xa0 && selectors<3)));
                source=low;
                ++selectors;
            } else if (v==0x065a1701) {
                assert(source==0xa0 && selectors==3);
                assert((low>>16)==0x18 || (low>>16)==0x19);
                codes[(low>>16)&1]=low&65535;
            } else if (v==0x060e1701) {
                assert((low>>16)==0x18 || (low>>16)==0x19);
                cap[(low>>16)&1]=low&65535;
            } else if (v==0x025e0701) {
                const unsigned banks=(spanMV>=2000 ? (loadMask&1):0)|
                    ((span1MV?span1MV:spanMV)>=2000 ? ((loadMask&2)<<1):0);
                assert((low&~(10u|banks))==0);
                latch=low;
                relayStates.push_back(low);
            } else {
                assert(v==0x0f422410 || v==0x0f462410);
                const auto wire=(uint64_t(high)<<32)|low;
                if ((loadMask>>((v>>18)&1))&1) {
                    const uint64_t w=terminationWord((v>>18)&1);
                    assert(wire==w || wire==(w|(1ull<<24)) || wire==0x4111fd6ddull);
                } else {
                    const bool other=v==0x0f462410;
                    assert(wire==trialWord(other && span1MV ? span1MV:spanMV,other && band1MHz ? band1MHz:bandMHz) ||
                           wire==0x4111fd6ddull);
                }
            }
        }
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(cmd==2 && b==7 && !dropped && ++writes<=123);
        if (a==0x2024c) {
            assert(events<2 && (events==0 ? v==16 : !(v&~2u)));
            wire.emplace_back(a,v);
            if (++events!=eventFault) reg(a)=v;
            return;
        }
        if (a==0x20e60 || a==0x20e5c || a==0x20e54) { serial(a,v); return; }
        if (a==0x2016c) {
            assert(v==(reg(a)==0?0x2000301u:0u));
            reg(a)=v;
            return;
        }
        assert(a==0x20168 && reg(0x2016c)==0x2000301);
        if (v==2) {
            assert(reg(a)==0x60202004 && ++phase<=7);
            slot=0;
            reg(a)|=natural?3:1;
        } else if (v==4) {
            if (phase!=noEdge) reg(a)|=2;
        } else {
            assert(v==1);
            reg(a)=0x60202004;
        }
    }
};
