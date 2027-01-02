#pragma once
#include "link_bus.hpp"
#include "../Driver/DMA/FiniteRecord.hpp"
namespace rec=topaz::record;

struct RecordBus: LinkBus {
    uint32_t available=1;
    unsigned referenceDivider=1;
    unsigned streamPeriodNS=1000,fractionalDivider=0,expectedSlots=2,expectedHoldoffTicks=0,holdoffWrites=0;
    unsigned expectedPre=160000,expectedPost=170001,sharedBytes=536870912;
    // Upper words of the same two counts. Only slow deep records use them.
    unsigned preHigh=0,postHigh=0;
    unsigned streamReset=0, biasWrites=0;
    unsigned armed=0, latches=0, starts=0, resets=0, adc=0, captures=0, stopCommands=0;
    unsigned injected=0, activePolls=0, response=10, unplug=0;
    bool clockPair=false;
    unsigned rollingInput=0,rollingSelections=0;
    unsigned clockWrites=0;
    bool liveMode=false, blockMode=false, crossMode=false, ringMode=false;
    unsigned expectedBias() const { return blockMode ? unsigned(PXIeStreamBias) : liveMode ? 0 : rec::bias; }
    unsigned inputForBias() const { return expectedBias() ? expectedBias()-1 : 0; }
    unsigned sampleDivisor() const { return crossMode?referenceDivider:blockMode?(fractionalDivider ? fractionalDivider:5u*streamPeriodNS/4u):liveMode?unsigned(PXIeLiveDivisor):rec::divisor; }
    bool patterned() const { return blockMode ? !PXIeStreamNormalADC : liveMode ? !PXIeLiveNormalADC : !PXIeRecordNormalADC; }
    bool testMode=false, arm=false, latched=false;
    unsigned routeChanges=0;
    unsigned select=0, pulses=0, progress=0;
    bool triggerNeeded=false, slowIdle=false;
    std::vector<unsigned> waits;
    RecordBus() {
        for (unsigned i=0;i<16;++i) reg(0x2058+i*256)=2;
        reg(0x20168)=0x60202004; reg(0x20e58)=1; reg(0x201a0)=1;
    }
    void delayUS(unsigned us) {
        assert((us==500 || (expectedBias() && us==30000)) && cmd==2);
        time+=injected==19 ? 1 : us;
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        assert(cmd==2);
        LinkBus::MemoryRead32(b,a,v);
        if (io==unplug && unplug) available=0;
        if (*v==UINT32_MAX) return;
        if (a==0x201a0) assert(latched);
        if (a==0x201a0 && armed && !arm && (injected==1 || (slowIdle && stopCommands==1))) *v=10;
        if (a==0x201a0 && arm && injected==2) time+=24000;
        if (a==0x21030 && starts && injected==3) *v=1;
        if (a==0x2102c && injected==4) *v=1;
        if (a==0x20420 && injected==5) *v=1u<<27;
        if (a==0x20420 && injected==26) *v=3;
        if (a==0x201a0 && !armed && injected==6) *v=7;
        if (a==0x2109c && injected==7) *v=0;
        if (a==0x2109c && injected==8 && latches==2) *v+=64;
        if (a==0x210a0 && injected==9) *v=1;
        if (a==0x210a8 && injected==10) *v=1;
        if (a==0x210a4 && injected==11) *v=0;
        if (armed && injected==25 && a==0x210a4) *v=1;
        if (armed && injected==25 && a==0x2109c) *v=64;
        if (a==0x210a4 && armed && injected==22) *v=1;
        if (a==0x210a4 && armed && injected==23) *v=3;
        if (a==0x210a4 && latches==3 && injected==24) *v=1;
        if (a==0x201f8 && injected==12) *v=256;
        if (a==0x2024c && *v==16 && injected==13) *v=0;
        if (a==0x20184 && adc==2 && injected==14) *v=8;
        if (a==0x20100 && adc==2 && injected==15) *v=9;
        if (a==0x20e58 && adc==1 && injected==16) *v=0;
        if (a==0x20e58 && adc==0 && injected==17) *v=0;
        if (a==0x24800 && adc==2 && injected==18) *v=1;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(b==7 && cmd==2 && available);
        ++writes;
        switch (a) {
        case 0x20e60: assert(expectedBias() && adc==1 && v==4); break;
        case 0x20e5c:
            assert(v==(0x811180|PXIeADCMode) || v==(0x810180|PXIeADCMode) || (expectedBias() && adc==1 && (v==0 ||
                   v==0x111fd6dd || v==0x188200+inputForBias()*65536 || v==0x188000+inputForBias()*65536)));
            break;
        case 0x20e54:
            if (v!=0x02021710) {
                assert(expectedBias() && adc==1);
                const auto word=reg(0x20e5c);
                if (v==0x065a1701) {
                    assert(word==0x188000+inputForBias()*65536 || word==0x188200+inputForBias()*65536);
                } else if (v==0x0f422410+inputForBias()*262144) {
                    assert(word==0x111fd6dd && reg(0x20e60)==4);
                } else assert(v==0x025e0701 && !word);
                assert(++biasWrites<=6);
                break;
            }
            assert(adc<2);
            testMode=reg(0x20e5c)==(0x811180|PXIeADCMode);
            ++adc;
            assert(testMode==(adc==1 && patterned())); break;
        case 0x31054: assert(v==1 && starts==2 && !reg(0x2102c) && !armed && streamReset==0);
            ++streamReset; break;
        case 0x31000: assert(v==1 && starts==2 && !armed && streamReset==1);
            ++streamReset; break;
        case 0x2104c:
            assert(v==0x40000000 && (!starts || streamReset==2));
            if (starts) ++streamReset;
            break;
        case 0x20780: assert(v==0x13); break;
        case 0x2024c: assert(v==16 || v==0 || v==2); break;
        case 0x20e0c:
            assert((liveMode || PXIeRecordWaitReference) && !arm && routeChanges<2);
            assert(v==(routeChanges ? 0x20002e : 0x200020));
            ++routeChanges;
            break;
        case 0x20a5c: case 0x20a54: case 0x20a50: case 0x20a58: {
            constexpr unsigned route[]={0x20a5c,0x20a54,0x20a50,0x20a58};
            if (select<4) {
                assert(!armed && a==route[select] && v==(((liveMode || PXIeRecordWaitReference) && select==3)?0x18000:0x4000));
                ++select;
            } else if ((liveMode || PXIeRecordWaitReference) && !arm) {
                assert(routeChanges==1 && a==0x20a58 && v==0x4000);
            } else {
                constexpr unsigned commands[]={0x20a50,0x20a54,0x20a58};
                assert(!latched && arm && (waits.empty() ? pulses<3 && a==commands[pulses] : (pulses<expectedSlots && a==0x20a58)));
                const bool ref=(liveMode || PXIeRecordWaitReference) && a==0x20a58;
                if (!progress) { assert(v==(ref?0x14000:0x8000)); progress=1; }
                else { assert(v==(ref?0x18000:0x4000)); progress=0; ++pulses; }
            }
            break;
        }
        case 0x20184:
            assert(v==0 || v==4 || v==0x24 || v==0x28 || v==8 || v==1);
            if (v==4 || v==8) latched=false;
            if (v==1) {
                assert(select==4);
                assert(biasWrites==(expectedBias() ? 3 : 0));
                assert(adc==1 && testMode==patterned() && !armed && !arm && streamReset==3 && reg(0x202a0)==expectedSlots && reg(0x201d0)==257 && resets==1);
                ++armed;
            } else if (v==8) {
                assert(adc==1 && testMode==patterned() && armed);
                if (!arm) ++captures;
                arm=true;
            } else if (v==0x28) {
                assert(adc==1 && testMode==patterned() && arm);
                assert(!latched);
                latched=true;
                const unsigned seq[]={2,4,5,10};
                if (!waits.empty()) reg(0x201a0)=waits[activePolls<waits.size()?activePolls++:waits.size()-1];
                else reg(0x201a0)=triggerNeeded?seq[pulses]:(activePolls++<n ? 7 : response);
            } else if (v==0x24) {
                latched=true;
                if (armed) ++stopCommands;
                arm=false;
                reg(0x201a0)=1;
            }
            break;
        case 0x21088: assert(v==++starts && starts<=2); break;
        case 0x21014: assert(v==((crossMode||ringMode)?sharedBytes/expectedSlots:blockMode?PXIeStreamStride:262144)); break;
        case 0x21010: assert(v==((crossMode||ringMode)?sharedBytes:blockMode?PXIeStreamStride*2:524288)); break;
        case 0x2102c: assert(v==1 && starts==2); v=0; break;
        case 0x20134:
            assert(clockPair && cmd==2 && !arm);
            if (crossMode) assert(referenceDivider>1);
            else assert(ringMode && ((rollingInput && (fractionalDivider==8 || fractionalDivider==9 || streamPeriodNS==8 || fractionalDivider==12)) ||
                    fractionalDivider==16 || fractionalDivider==17 ||
                    fractionalDivider==18 || fractionalDivider==19 || fractionalDivider==27 || fractionalDivider==36 ||
                    fractionalDivider==37 || fractionalDivider==38 || streamPeriodNS==12 || streamPeriodNS==16 || streamPeriodNS==20 || streamPeriodNS==24 ||
                streamPeriodNS==32 || streamPeriodNS==40 || streamPeriodNS==64 || streamPeriodNS==80 || streamPeriodNS==100 || streamPeriodNS==400 || streamPeriodNS==2000 || streamPeriodNS==4000 || streamPeriodNS==10000));
            assert(clockWrites<2 && v==(clockWrites ? 0x6801e848u:0xe801e848u));
            ++clockWrites;
            break;
        case 0x20420:
            if (rollingInput) {
                assert(clockPair && clockWrites==1 && reg(0x20424)==rollingInput-1 &&
                       (v==(0x31000000|2*sampleDivisor()) || v==(0x09000000|2*sampleDivisor())));
            } else if (clockPair) {
                assert(clockWrites==1 && (v==(0x32000000|sampleDivisor()) || v==(0x0a000000|sampleDivisor())));
            } else assert(v==(0x30000000|sampleDivisor()) || v==(0x8000000|sampleDivisor()));
            v&=~(1u<<27); break;
        case 0x202a0: assert(v==expectedSlots && (v==2 || (crossMode && (v==1 || v==4 || v==8 || v==16)))); break;
        case 0x2042c: assert(v==1); break;
        case 0x20290: assert(v==(crossMode ? expectedPre : liveMode ? 128*sampleDivisor() : rec::preTicks)); break;
        case 0x20298: assert(v==(crossMode ? expectedPost : liveMode ? (rollingInput ? 132:136)*sampleDivisor()+1 : rec::postTicks)); break;
        case 0x21098:
            assert(v==16 || v==1);
            if (v==16) assert(!resets++);
            else {
                ++latches;
                reg(0x2109c)=armed ? (injected==20 ? 0 : 4160) : 0;
                reg(0x210a4)=armed ? 2 : (injected==21 ? 1 : 0);
            }
            break;
        case 0x20294: assert(v==(crossMode ? preHigh:0)); break;
        case 0x2029c: assert(v==(crossMode ? postHigh:0)); break;
        case 0x20424: assert(v==(rollingInput==2 && !rollingSelections++ ? 1u:0u)); break;
        case 0x21038:
        case 0x201c8: case 0x202a4: assert(!v); break;
        case 0x201cc: assert(!armed && v==expectedHoldoffTicks); ++holdoffWrites; break;
        case 0x201d0: assert(!armed && v==257); break;
        default: assert(false);
        }
        reg(a)=v;
    }
};
