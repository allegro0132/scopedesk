#pragma once
#include "record_bus.hpp"
#include <memory>
#include "wave_bus.hpp"
#include "../Driver/DMA/StreamBlocks.hpp"
namespace seq=topaz::stream;
struct Controller: RecordBus {
    unsigned failure=0, reads=0;
    uint64_t epoch=0;
    unsigned simulatedStep=seq::step;
    unsigned initialRecords=0,initialBytes=0;
    Controller() {
        liveMode=blockMode=true;
        waits={3,5}; reg(0x2024c)=2;
        reg(0x2160)=1; reg(0x2260)=2;
    }
    void pause() { time+=failure==15 ? 35 : 10; }
    void delayUS(unsigned us) {
        assert(cmd==2 && us>0 && (us<=5*streamPeriodNS || (streamPeriodNS<=100 && us<=2000) || (us==30000 && !arm && PXIeStreamBias!=0)));
        time+=failure==1 && arm ? 0 : us;
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        RecordBus::MemoryRead32(b,a,v);
        time+=3;
        if (*v==UINT32_MAX) return;
        if (a==0x201a0 && arm && failure==2 && reads==1) *v=10;
        if (a==0x201f8 && arm && failure==3 && reads==2) *v=0x100;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(cmd==2 && (!arm || a!=0x20a58));
        RecordBus::MemoryWrite32(b,a,v);
        if (a==0x20184 && v==1) epoch=time;
        if (a==0x21098 && v==1 && !armed) {
            reg(0x210a4)=initialRecords;
            reg(0x2109c)=initialBytes;
            if (failure==18) reg(0x2109c)=64;
        }
        if (a==0x21098 && v==1 && armed) {
            reg(0x210a4)=0;
            if (arm) {
                reg(0x2109c)=64+((time-epoch)*8000/streamPeriodNS&~63ull);
                if (failure==4 && latches==2) reg(0x2109c)=seq::target(0);
                if (failure==5 && latches==3) reg(0x2109c)=seq::target(0)-1;
                if (failure==6 && reads==3) reg(0x210a4)=1;
                if (failure==7 && reads==1) reg(0x2109c)=seq::span-2;
                if (failure==8 && reads==1) reg(0x2109c)=64;
            } else {
                reg(0x2109c)=ringMode ? (reads+1)*simulatedStep : seq::span-65536;
                if (failure==9 && latches==seq::count+5) ++reg(0x2109c);
                if (failure==10) reg(0x2109c)=2048;
            }
        }
    }
};

struct Window: WaveBus {
    bool shift=false, wrong=false, secondBoard=false;
    unsigned lapBase=0;
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        WaveBus::MemoryWrite32(b,a,v);
        // WaveBus fault 23 injects only the initial 0x53 status. After
        // recovery the resulting ADC payload must still be well formed.
        if (a==0x21088 && v==16 && (!fault || fault==23)) {
            for (unsigned i=0;i<initial/2;++i) {
                unsigned n=i+(lapBase+seek)/2+(shift ? 4 : 0);
                const uint16_t word=(bool(PXIeStreamNormalADC)!=wrong) ?
                    uint16_t(((n%73)-(secondBoard ? 64u : 0u))<<6) : uint16_t(n/4%11==n%4 ? 0xd540 : 0x7fc0);
                data[0][2*i]=uint8_t(word); data[0][2*i+1]=uint8_t(word>>8);
            }
        }
    }
};
