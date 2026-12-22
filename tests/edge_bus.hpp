#pragma once
#include "analog_bus.hpp"
#include "../Driver/Tomic/TomicEdge.hpp"
#include <fstream>

namespace trig=topaz::trigger;
struct InputBus: RecordBus {
    unsigned statusReads=0,badRead=0,xorBits=1;
    unsigned reverseFault=0, lastOffset=0, zeroCode[2]{32768,32768};
    bool burstChecks=false;
    unsigned cap[2]{},steps=0, records=0, commands=0, ready=0, blocked=0, fault=0, channel=0;
    unsigned low=0, high=0, sourceCommands=0, lostAt=0, access=0, thresholdCount=0, selected=0;
    unsigned spanMV=1000,bandMHz=20,span1MV=0,band1MHz=0,loadMask=0,routed=0;
    std::vector<unsigned> latchSteps;
    bool rising=true, gone=false, sourceSet=false;
    std::vector<std::pair<unsigned,unsigned>> serial;
    InputBus(bool second) : channel(second?1:0),rising(!second) {
        liveMode=blockMode=true;
        reg(0x2024c)=2; reg(0x2160)=1; reg(0x2260)=2;
        reg(0x201f8)=0xc03; reg(trig::rx)=2;
    }
    void ConfigurationWrite16(unsigned a,uint16_t v) {
        assert(v==0 || v==2);
        LinkBus::ConfigurationWrite16(a,v);
    }
    void delayUS(unsigned us) {
        if (loadMask && us>=1000) {
            assert(cmd==2 && !arm && (us==1000 || us==10000 || us==6650 || us==6050 || us==2050 || us==2650 ||
                   us==40050 || us==30050 || us==10050 || us==40650 || us==30650 || us==10650 ||
                   us==40600 || us==30600 || us==10600 || us==40000 || us==30000 ||
                   us==42650 || us==32650 || us==12650 || us==42050 || us==32050 || us==12050));
            time+=us;
            return;
        }
        assert(cmd==2 && (us==500 || us==10000 || us==2000 || us==30000 || us==30650 || us==6650 || us==10650 || us==40650 || us==40600 || us==10600 || us==30600));
        time+=us;
        if (fault==11 && us==2000) --time;
        if (fault==12 && us==2000) time+=300000;
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        assert(cmd==2 && b==7 && !gone);
        if (++access==lostAt) { *v=UINT32_MAX; gone=true; return; }
        if (a==0x20e58 && ++ready==blocked) reg(a)=0;
        RecordBus::MemoryRead32(b,a,v);
        if (a==trig::rx && fault==16) *v=selected ? 0x3c076:2;
        if (a==trig::mux && fault==16) *v=0;
        if (a==trig::tx && fault==1) *v=1;
        if (a==trig::mux && fault==2 && selected) *v=0x6071;
        if (a==0x20e00 && *v==0x11df && fault==3) *v=0;
        if (a==0x201a0 && arm) {
            *v=records>=expectedSlots?10:5;
            if (!activePolls || (fault==4 && !steps)) *v=3;
            if (fault==5 && !steps) *v=6;
            if (fault==6 && steps==1) *v=10;
            if (fault==14 && steps==7) *v=5;
        }
        if (a==0x201f8 && *v!=UINT32_MAX) {
            if (sourceCommands==4) *v&=~loadMask;
            if (arm && fault==7) *v|=0x100;
            if (++statusReads==badRead) *v^=xorBits;
        }
        if (a==0x2109c && armed) *v=records==expectedSlots?0:(fault==8?512:1024*latches);
        if (a==0x210a4 && armed) *v=records + unsigned(fault==10 && !arm);
    }
    void command(unsigned v) {
        ++commands;
        serial.emplace_back(v,low);
        if (v==0x065a1701) {
            assert((low>>16)==0x18 || (low>>16)==0x19);
            if (arm) {
                unsigned slot=(low>>16)&1;
                assert(slot==(steps==0 ? 1-channel : channel));
                assert(steps<=(burstChecks ? 5*expectedSlots-4:6u));
                const auto code=low&0xffff;
                if (steps>=2 && (burstChecks ? (steps-1)%5!=0:steps<=5)) {
                    assert(rising ? code<lastOffset : code>lastOffset);
                    if (reverseFault==steps) ++records;
                } else {
                    assert((code>zeroCode[slot])==rising && code!=zeroCode[slot]);
                    if (slot==channel && fault!=9) ++records;
                }
                lastOffset=code;
                if (fault==13 && steps==2) ++records;
                if (fault==15 && !steps) ++records;
                ++steps;
            }
        } else if (v==0x060e1701) {
            assert(!arm && ((low>>16)==0x18 || (low>>16)==0x19));
            cap[(low>>16)&1]=low&65535;
        } else if (v==0x025e0701) {
            unsigned extra=(spanMV>=2000 ? (loadMask&1):0)+
                ((span1MV ? span1MV:spanMV)>=2000 ? ((loadMask&2)<<1):0);
            assert(!(low&~(10u|extra)));
            if (loadMask) latchSteps.push_back(low);
        }
        else if (v==0x02520701) {
            assert(!arm && sourceCommands<5);
            if (low!=0x80) {
                assert(reg(0x2024c)==16 && sourceCommands<=3);
                assert(low==(sourceCommands<3 ? 0xa0 : 0xa1+channel));
            }
            ++sourceCommands;
        } else if (v==0x06561701) {
            assert(!arm && (low>>16)==(0x18+(thresholdCount%2)) && !(low&15));
            ++thresholdCount;
        } else {
            const unsigned i=(v-0x0f422410)>>18;
            assert(i<=2 && v==0x0f422410+(i<<18));
            const auto word=(uint64_t(high&~3u)<<32)|low;
            const unsigned route=high&3;
            const unsigned spanMV=i && span1MV ? span1MV:this->spanMV;
            const unsigned bandMHz=i && band1MHz ? band1MHz:this->bandMHz;
            if (loadMask && i<2) {
                assert(!arm && (!(loadMask&(1<<i)) || spanMV<=5000));
                bool lowZ=loadMask&(1<<i);
                uint64_t expected=lowZ ? AnalogBus::loadedWord(spanMV,bandMHz):trialWord(spanMV,bandMHz);
                if (route) {
                    assert(route==(channel==i ? 2u:1u) && word==expected);
                    assert(!(routed&(1u<<i)));
                    routed|=1u<<i;
                } else assert(word==expected || word==(expected|(1ull<<24)) || word==0x4111fd6ddull);
            } else assert(word==0x4111fd6ddull || (i<2 && word==trialWord(spanMV,bandMHz)));
            assert(route<=2);
            if (arm) assert(route==(i==channel?2:1));
        }
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(cmd==2 && b==7 && !gone && a!=trig::tx && a!=0x24800 && a!=0x26800);
        if (a==0x20e60) { high=v; return; }
        if (a==0x20e5c && v!=0x810184) { low=v; return; }
        if (a==0x20e54 && v!=0x02021710) { command(v); return; }
        if (a==0x20e00) {
            assert(!arm && (v==0x10df || v==0x11df)); reg(a)=v; return;
        }
        if (a==0x20e0c && v!=0x200020 && !sourceSet && sourceCommands==4 &&
            !serial.empty() && serial.back().first==0x0f4a2410 && high==5) {
            assert(!arm && (v==0x20002e || (rising && v==0x20002c)));
            sourceSet=true;
            return;
        }
        if (a==trig::rx && v!=0x4000) {
            assert(!armed && !arm && (v==0x10000 || v==0 || v==0x200148));
            if (v==0x10000) { assert(select==3); ++select; }
            if (v==0x200148) ++selected;
            reg(a)=v;
            return;
        }
        if (a==trig::mux) {
            assert(!arm && (v==15 || v==0 || v==0x6000f)); reg(a)=v; return;
        }
        RecordBus::MemoryWrite32(b,a,v);
    }
};

