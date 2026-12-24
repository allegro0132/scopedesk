#pragma once
#include <memory>
#include "edge_fast_bus.hpp"
#include "../Driver/Tomic/TomicPassive.hpp"

namespace passive=analog::passive;
using Status=passive::Status;

struct PassiveEvents:EdgeBus {
    unsigned incoming=2,slots=0,late=0,masterStarts=0,issue=0;
    bool wrapped=false;
    uint64_t liveCursor=0;
    void afterLive(uint64_t cursor,unsigned idle=0x402) {
        liveCursor=cursor;
        expectedIdle=reg(0x24800)=idle;
        reg(0x2160)=0x1000c001;
        reg(0x2260)=0x1000c002;
    }
    static constexpr uint64_t wrap=PXIeCrossStride/64;
    uint64_t duration(unsigned index) const {
        return index? 293750:(wrapped? wrap-8 : 312500);
    }
    static constexpr uint64_t a=10000;
    explicit PassiveEvents(unsigned mv,unsigned key,uint32_t preset=0):EdgeBus(false) {
        board.crossMode=true;
        board.ringMode=false;
        PXIeSenseChoice c{};
        if (preset) {
            PXIeTomicPosition pos{};
            PXIeTomicPreset trigger{},other{};
            assert(pxieInputFromSweep(key,preset,PXIeStampAPI,&c,&pos,&trigger) &&
                   pxieTomicPairMember(preset,PXIeStampAPI,1,&other));
            board.span1MV=other.rangeMV;
            board.band1MHz=other.bandMHz;
        } else assert(pxieInputChoice(key,mv,&c));
        board.spanMV=mv;
        board.loadMask=key>>26;
        board.channel=c.input;
        board.rising=c.rising;
    }
    void ConfigurationWrite16(unsigned where,uint16_t value) {
        if (value==6) {
            assert(!grants && confirm==2 && board.latched && board.arm && board.records==2 &&
                   !board.steps && board.reg(0x20e00)==analog::analogClock);
            ++masterStarts;
        }
        EventsBus::ConfigurationWrite16(where,value);
        board.cmd=cmd;
    }
    void delayUS(unsigned us) {
        EdgeBus::delayUS(us);
        if (board.arm && !confirm && us==500 && issue==1) --time;
    }
    void MemoryRead32(unsigned bar,unsigned regID,uint32_t *v) {
        EdgeBus::MemoryRead32(bar,regID,v);
        if (*v==UINT32_MAX || board.gone) return;
        if (issue==13 && regID==0x26800 && reset==2 && (*v&0x700)==0x400) *v|=8;
        if (!board.armed && liveCursor) {
            if (regID==0x2109c) *v=uint32_t(liveCursor);
            if (regID==0x210a0) *v=uint32_t(liveCursor>>32);
        }
        if (regID==trig::rx) *v=board.selected ? (board.reg(0x20e00)==analog::analogClock ? 0x46:0x3c076):(liveCursor ? 0x3c076:2);
        if (regID==0x201a0 && board.arm) {
            unsigned j=slots++;
            if (j<late) {*v=5;return;}
            j-=late;
            if (j<3) *v=3;
            else if (j<4 || !incoming) *v=5;
            else if (j<7) *v=6;
            else if (j<9) {*v=3;board.records=1;}
            else if (j<10 || incoming==1) *v=5;
            else if (j<13) *v=6;
            else {*v=10;board.records=2;}
            if (issue==2 && j==3) *v=1;
            if (issue==3 && j==4) *v=10;
            if (issue==4 && j==2) time+=60000;
        }
        if (board.arm && issue==5 && regID==0x201f8) *v|=0x100;
        if (board.arm && issue==6 && regID==0x2109c) *v=64;
        if (!board.arm && board.armed && issue==7 && regID==0x210a4) *v=3;
        if (!board.arm && board.armed && issue==8 && regID==0x2109c) *v=3;
    }
    void MemoryWrite32(unsigned bar,unsigned regID,uint32_t value) {
        assert(regID!=0x20a34 && regID!=0x20e20 && regID!=trig::tx);
        if (board.arm) assert(regID!=0x20e54 && regID!=0x20e5c && regID!=0x20e60);
        EdgeBus::MemoryWrite32(bar,regID,value);
        if (regID!=0x26810 || fault || scenario>=7) return;
        constexpr unsigned tags[]={2,3,7,5,2,4,3,7,4,5};
        const auto ref=a+duration(0), b=ref+175000, other=b+duration(1);
        const uint64_t val[]={a,ref,ref,(ref+3)*4096+0xac,b,ref-a+170002,
                                  other,other,other-b+170002,(other+2)*4096+0xa32};
        for (unsigned j=0;j<10;++j) {
            auto x=val[j];
            if (issue==9 && j==9) x=0;
            if (issue==10 && j==6) ++x;
            if (issue==11 && j==4) x=ref+1;
            if (issue==12 && j==5) x=100;
            if (issue==14 && (j==4 || j==6 || j==7)) x+=3000000;
            if (issue==14 && j==9) x+=3000000ull*4096;
            pxie::putLE64(data[0]+8*j,(uint64_t(tags[j])<<61)|x);
        }
    }
};
inline analog::Sweep frontCheck(const AnalogCal &cal,unsigned mv,unsigned band=20,
                                unsigned mv1=0,unsigned band1=0) {
    // The fake bus includes three full DMA buffers, up to 24 MiB.
    auto storage=std::make_unique<AnalogBus>();
    auto &bus=*storage;
    bus.spanMV=mv;
    bus.bandMHz=band;
    bus.span1MV=mv1;
    bus.band1MHz=band1;
    const auto preset=pxieTomicLivePreset(mv,band);
    const auto other=mv1 ? pxieTomicLivePreset(mv1,band1):preset;
    analog::Sweep s;
    analog::Qualify<AnalogBus,AnalogBus>(&bus,7,bus,s,&bus.available).run(&cal,pxieTomicSweepKey(preset,other,PXIeStampAPI));
    assert(s.ok());
    return s;
}

// Synthetic 1 kHz pulse on an ideal 10 Vpp range. Use equal positive
// and negative amplitudes when the threshold is near or below zero.
// This is a known byte sequence for reconstruction tests, not calibration
// evidence. Each physical window is regenerated from its own seek.
struct PassiveWave : WaveBus {
    bool second=false,rising=true,bipolar=false;
    uint64_t center=0;
    static constexpr unsigned period=1250000,span=PXIeCrossStride/8;
    static uint64_t sample(bool second,bool rising,unsigned segment,int64_t relative,bool bipolar=false) {
        // The virtual second input has a small deterministic crosstalk-
        // independent baseline. Dither is different in every lane and slot.
        int64_t phase=(relative+int64_t(32)*period)%period;
        bool high=(phase<period/2)==rising;
        uint64_t result=0;
        for (unsigned lane=0;lane<4;++lane) {
            int noise=int((phase*17+lane*5+segment*9)%13)-6;
            int value=(lane/2==unsigned(second)? ((high?338:0)-(bipolar?169:0)):int(7*lane)-32)+noise;
            result|=uint64_t(uint16_t(unsigned(value)<<6))<<(lane*16);
        }
        return result;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        WaveBus::MemoryWrite32(b,a,v);
        if (a!=0x21088 || v!=16 || fault) return;
        for (unsigned j=0;j<initial/8;++j) {
            const uint64_t pos=j+seek/8;
            const int64_t relative=int64_t((pos+span/2-center)&(span-1))-span/2;
            pxie::putLE64(data[0]+8*j,sample(second,rising,slot,relative,bipolar));
        }
    }
};
