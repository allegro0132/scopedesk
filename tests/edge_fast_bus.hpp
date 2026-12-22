#pragma once
#include "edge_events_bus.hpp"
#include "stream_bus.hpp"
#include "../Driver/Tomic/TomicFullEdge.hpp"
#include <type_traits>
#include <memory>
namespace fast=analog::fullRate;

// Keep both ADC responses and event DMA in the same virtual PCI model.
// Counters advance across entire 256 MiB slots during one 30 ms wait.
struct FastBus: EdgeBus {
    unsigned problem=0,observed=0,oldCount=0,oldTransfer=16,oldProgress=0;
    uint64_t firstTick=10000;
    // Simulate the live RX port, whose readback differs from the last
    // command. Match the two stable post-restore observations on v98-v101.
    bool liveReceiver=false;
    uint32_t idleRead=2;
    static constexpr uint64_t wrap=PXIeCrossStride/64;
    explicit FastBus(bool second):EdgeBus(second) {
        board.crossMode=true;
        board.ringMode=false;
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        EdgeBus::MemoryRead32(b,a,v);
        if (*v==UINT32_MAX || board.gone) return;
        if (liveReceiver && a==trig::rx)
            *v=board.selected ? (board.reg(0x20e00)==analog::analogClock ? 0x46:0x3c076):idleRead;
        if (a==0x22a0 && !startedOnce && !scenario) *v=oldTransfer;
        if (a==0x210a4 && !board.armed) *v=oldCount;
        if (a==0x2109c && !board.armed) *v=oldProgress;
        if (problem==5 && a==0x20420) *v=1250;
        if (!board.armed || board.records==2) return;
        if (a==0x2109c) {
            constexpr uint32_t progress[]={10485760,50532352,650000000,410000000,450000000,660000000,830000000,1020000000,1221000000};
            if (board.fault==8 || observed>=9) return;
            *v=progress[observed];
            if (problem==1 && observed==2) *v=3000000; // discontinuity
            if (problem==2 && observed==2) *v=940000000; // later than the first reference
            if (problem==3 && observed==5) *v+=1; // partial group
            ++observed;
        }
        if (problem==4 && a==0x210a0) *v=1; // beyond initial 16-wrap envelope
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        EdgeBus::MemoryWrite32(b,a,v);
        if (a!=0x26810 || fault || scenario>=7) return;
        const uint64_t d0=3*wrap-8, d1=5*wrap+16;
        const uint64_t start=firstTick,ref=start+d0,next=ref+(problem==6 ? 9000:200000),other=next+d1;
        const uint64_t fine=(ref+3)*4096+0xac;
        const uint64_t tags[]={2,3,7,5,2,4,3,7,4,5};
        const uint64_t values[]={start,ref,ref,fine,next,d0+170002,other,other,d1+170002,(other+2)*4096+0xa32};
        for (unsigned i=0;i<10;++i) {
            uint64_t x=values[i];
            if (problem==7 && i==3) x+=4096*128;
            if (problem==8 && i==9) x=0;
            if (problem==9 && i==7) ++x;
            if (problem==10 && i==5) x+=8;
            pxie::putLE64(data[0]+8*i,(tags[i]<<61)|x);
        }
    }
};

struct StepBus: WaveBus {
    bool second=false, invertPolarity=false, burstShape=false;
    unsigned injection=0;
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        WaveBus::MemoryWrite32(b,a,v);
        if (a!=0x21088 || v!=16 || fault) return;
        const unsigned span=burstShape ? stride/8:PXIeCrossStride/8;
        const unsigned center=slot && !(burstShape && (slot+1)*stride==2*PXIeCrossStride) ? 128:span-64;
        for (unsigned j=0;j<initial/8;++j) {
            const unsigned n=j+seek/8;
            const bool later=((n-center)&(span-1))<span/2;
            const int polarity=(second!=invertPolarity?-1:1)*(injection==2 ? -1:1);
            const int sign=(later ? 1:-1)*polarity;
            for (unsigned i=0;i<4;++i) {
                bool target=i/2==unsigned(second);
                if (injection==1) target=(i%2==unsigned(second));
                const int magnitude=injection==4 ? 25:injection==5 ? 370:injection==6 && i%2 ? 158:128;
                int x=target ? sign*magnitude:111;
                if (injection==7 && !target && later) x+=21;
                if (injection==8 && target) x+=149;
                if (injection==9 && target && slot==1) x=0;
                x+=int((n+3*i)%11)-5;
                if (injection==3 && !n && i==0) x=-512;
                const uint16_t word=uint16_t(unsigned(x)<<6);
                data[0][j*8+i*2]=uint8_t(word);
                data[0][j*8+i*2+1]=uint8_t(word>>8);
            }
        }
    }
};


