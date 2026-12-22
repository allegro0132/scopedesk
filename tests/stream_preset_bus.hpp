#pragma once
#include "stream_bus.hpp"
#include "passive_bus.hpp"
#include "band_fixture.hpp"
#include <cstdlib>
#include <cstdio>
using namespace topaz::stream;

struct PresetBus:Controller {
    AnalogBus serial;
    PresetBus() {reg(0x201f8)=0xc03;}
    unsigned settling=0,statusReads=0,badRead=0,xorBits=1;
    unsigned activity=0,issue=0,observations=0,settles=0,seenAtArm=0,total=0,failAt=0,afterLost=0;
    bool removed=false;
    unsigned pulse=0,probeWrites=0,probeMv=0,probeBand=0;
    uint32_t route=0;
    bool driving=false;
    void delayUS(unsigned us) {
        if (cmd==2 && serial.loadMask && !arm && us>=1000) {
            assert(us==1000 || us==10000 || us==6650 || us==6050 || us==2050 || us==2650 ||
                   us==40050 || us==30050 || us==10050 || us==40650 || us==30650 || us==10650 ||
                   us==40600 || us==30600 || us==10600 || us==40000 || us==30000 ||
                   us==42650 || us==32650 || us==12650 || us==42050 || us==32050 || us==12050);
            ++settles;
            time+=us-(issue==4 && settles==3);
        } else if (!arm && us>=6650) {
            assert(cmd==2 && (us==6650 || us==10000 || us==10650 || us==30650 || us==40650 || us==40600 || us==10600 || us==30600));
            ++settles;
            time+=us-(issue==4 && settles==3);
        } else Controller::delayUS(us);
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        if (removed) {++afterLost;*v=UINT32_MAX;return;}
        if (++total==failAt) {removed=true;*v=UINT32_MAX;return;}
        Controller::MemoryRead32(b,a,v);
        if (issue==10 && a==0x20420) *v&=~0x02000000u;
        if (a==0x201f8 && *v!=UINT32_MAX && serial.loadMask) {
            if (serial.selectors==3) *v&=~serial.loadMask;
            if (++statusReads==badRead) *v^=xorBits;
        }
        if (a==0x20e58 && settling) {--settling;*v=0;}
        if (pulse && arm && (a==0x20a30 || a==0x20a34 || a==0x20a10)) {
            assert(cmd==2 && reads==64 && serial.selectors==3 && !serial.loadMask);
            *v=a==0x20a34 && pulse==1 ? route:0;
            return;
        }
        if (a==0x20a30) {
            assert(!arm && cmd==2);
            ++observations;
            if (observations==issue) *v=0x130;
        }
        if (a==0x20e58 && ((issue==5 && serial.sent==2) ||
                            (issue==6 && serial.selectors==4))) *v=0;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        if (pulse && (a==0x20a34 || a==0x20e20)) {
            assert(!removed && cmd==2 && arm && reads==64 && serial.selectors==3 &&
                   !serial.loadMask && serial.spanMV==probeMv && serial.bandMHz==probeBand &&
                   ((probeMv==10000 && probeBand==20) || (probeMv==1000 && (probeBand==20 || probeBand==300))));
            const uint32_t seq[]={0x130,2,1,0x30,0};
            assert(probeWrites<5 && seq[probeWrites]==v &&
                   a==((probeWrites==1 || probeWrites==2)?0x20e20u:0x20a34u));
            ++probeWrites;
            if (a==0x20a34) route=v;
            else driving=v==2;
            return;
        }
        assert(!removed && a!=0x20a30 && a!=0x20a34 && a!=0x20a10);
        if ((a==0x20e54 || a==0x20e60 || a==0x20e5c) && adc>=1 &&
            v!=0x02021710 && v!=(0x810180|PXIeADCMode) && v!=(0x811180|PXIeADCMode)) {
            assert(b==7 && cmd==2 && !arm);
            ++activity;
            if (a==0x20e54 && v==0x065a1701 && serial.selectors==4) {
                assert((serial.low&0xffff)==0x8000 && (serial.low>>17)==12);
                serial.codes[(serial.low>>16)&1]=0x8000;
                ++serial.sent;
            } else {
                serial.reg(0x2024c)=16;
                serial.serial(a,v);
            }
            // Reproduce the 276 status reads observed for 20 commands on v118.
            if (a==0x20e54) settling=serial.sent==20 ? 8:12;
            return;
        }
        if (a==0x20184 && v==1) {
            assert(serial.selectors==3 && serial.source==0xa0 && observations==2 && activity);
            seenAtArm=activity;
        }
        Controller::MemoryWrite32(b,a,v);
    }
};
