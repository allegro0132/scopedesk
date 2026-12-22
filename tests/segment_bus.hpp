#pragma once
#include "passive_bus.hpp"
#include "band_fixture.hpp"
#include "../Driver/Tomic/TomicInput.hpp"
#include <array>
#include <cstring>

namespace seg=topaz::analog::fullRate;
template<unsigned N>
struct SegmentsBus:PassiveEvents {
    static_assert(N==1 || N==2 || N==4 || N==8 || N==16);
    using Flow=topaz::dma::EventBatch<N>;
    static constexpr unsigned span=2u*PXIeCrossStride/N;
    uint64_t priorPair=0;
    unsigned priorRecords=0,priorBytes=0;
    void resumePair(uint64_t ref,unsigned round) {
        priorPair=ref;
        priorRecords=round==3 ? 0:N;
        priorBytes=round==4 ? 0:40*N;
        expectedIdle=reg(0x24800)=round==3 ? 0x40402:0x402;
        reg(0x2160)=0x1000c001;
        reg(0x2260)=0x1000c002;
    }
    bool shortArm=false;
    unsigned damage=0;
    bool previous=false;
    unsigned defect=0, progress=0;
    unsigned window=0, pauses=0;
    uint64_t firstDelay() const {
        // Fit the last reference before the simulated completion latch.
        // Preserve the long first wait whenever the remaining gaps fit.
        const uint64_t budget=(window==1 ? 91000ull:186000ull)*625/4;
        const uint64_t later=uint64_t(N-1)*board.expectedHoldoffTicks;
        assert(budget>later+board.expectedPre);
        return std::min<uint64_t>(window==1 ? 7031250:18906250,budget-later);
    }
    void delayUS(unsigned us) {
        if (window && board.arm && !confirm && us==(window==1 ? 1250u:2500u)) {
            time+=us;
            assert(cmd==2 && !grants && !masterStarts && ++pauses<=80);
            if (damage==25) --time;
            if (damage==26 && pauses==3) time+=220000;
            board.time=time;
        } else PassiveEvents::delayUS(us);
    }
    SegmentsBus(const analog::Sweep &s,unsigned key): PassiveEvents(s.profile.rangeMV,key,s.profile.key()) {
        incoming=N;
        board.expectedSlots=N;
        board.bandMHz=s.profile.bandMHz;
        extent=Flow::extent;
    }
    void ConfigurationWrite16(unsigned where,uint16_t value) {
        if (value==6) {
            assert(!grants && confirm==2 && board.latched && board.arm && board.records==N &&
                   !board.steps && board.reg(0x20e00)==analog::analogClock);
            ++masterStarts;
        }
        EventsBus::ConfigurationWrite16(where,value);
        board.cmd=cmd;
    }
    void MemoryRead32(unsigned bar,unsigned a,uint32_t *v) {
        EdgeBus::MemoryRead32(bar,a,v);
        if (*v==UINT32_MAX || board.gone) return;
        if (priorPair) {
            if (!board.armed && a==0x210a4) *v=damage==18 ? (N==1 ? 2:1):priorRecords;
            if (!board.armed && a==0x2109c && damage==19) progress=8;
            if (!startedOnce && a==0x22a0) *v=damage==20 ? 64:priorBytes;
            if (damage==21) defect=1;
            if (damage==22 && a==0x24800) *v=0x403;
        }
        if (a==0x210a4 && confirm==2 && scenario==4) *v=N-1;
        if (fault==4 && a==0x21030 && stoppedOnce) *v=0x13;
        if (a==trig::rx) *v=board.selected ? (board.reg(0x20e00)==analog::analogClock ? 0x46:0x3c076):2;
        if (!board.selected && previous && a==trig::rx) *v=defect==1 ? 2:0x3c076;
        if (board.selected && a==trig::rx && board.reg(0x20e00)!=analog::analogClock && defect==5) *v=0x3c077;
        if (!board.armed && previous && a==0x2109c) *v=progress+(defect==2 ? 8:0);
        if (!board.armed && previous && a==0x210a4 && (defect==3 || defect==4)) *v=defect-2;
        if (a==0x2109c && board.armed && !board.arm && defect==7) *v=0;
        // A fixed 0xc02 is valid for input 0 at 50 ohms. Change the
        // sensed state relative to the selected load, on either path.
        if (a==0x201f8 && board.arm && defect==8) *v^=1u;
        if (window && board.armed && incoming<N) {
            const unsigned bound=(window==1 ? 5u:9u)*PXIeCrossStride;
            if (a==0x2109c) {
                const unsigned nominal=window==1 ? 1000000000u:2000000000u;
                *v=board.arm ? nominal:nominal+64;
                if (damage==27 && board.arm) *v=bound;
                if (damage==28 && !board.arm) *v=bound;
                if (damage==29 && !board.arm) *v=nominal-64;
                if (damage==30) *v|=1;
                if (damage==32 && !board.arm) *v=0x80000000u;
            }
            if (a==0x210a0 && damage==31) *v=1;
        }
        if (a==0x201a0 && board.arm) {
            if (defect==6 && slots==10) {++slots;*v=6;return;}
            const unsigned tick=slots++;
            if (damage==33 && tick==1) {board.records=N;*v=10;return;}
            if (damage==1 && tick==3) {*v=1;return;}
            if (damage==2 && tick==3) {*v=10;return;}
            if (damage==3 && tick==4) time+=60000;
            // At 16 records the first wrap and all post-trigger tails fit inside
            // 38 ms. Use the same 500 us polls, including timeout cases.
            const unsigned warm=(window || N==16 || board.expectedHoldoffTicks) ? 76-4*N:24;
            if (!shortArm && tick<warm) {*v=tick<2 ? 3:5;return;}
            const unsigned j=shortArm ? tick:tick-warm;
            board.records=std::min(j/4,incoming);
            if (board.records==N) *v=10;
            else if (board.records==incoming) *v=5;
            else *v=j%4==0 ? 3:j%4==1 ? 5:6;
        }
        if (board.arm && a==0x201f8 && damage==4) *v|=0x100;
        if (board.arm && a==0x2109c && damage==5) *v=64;
        if (!board.arm && board.armed && a==0x210a4 && damage==6) *v=N-1;
        if (!board.arm && board.armed && a==0x2109c && damage==7) *v=1;
        if (board.arm && a==0x210a4 && damage==8) *v=N+1;
    }
    void MemoryWrite32(unsigned bar,unsigned a,uint32_t v) {
        assert(a!=0x20a34 && a!=0x20e20 && a!=trig::tx);
        if (board.arm) assert(a!=0x20e54 && a!=0x20e5c && a!=0x20e60);
        if (a!=0x26810) {EdgeBus::MemoryWrite32(bar,a,v);return;}
        assert(bar==7 && cmd==6 && confirm==2 && board.arm && board.latched && board.records==N);
        assert(!reg(a) && enabled && v==Flow::limit && ++grants==1);
        assert(prepared==3 && !completed);
        reg(a)=v;
        if (fault==1) return;
        std::array<uint64_t,5*N> cells{};
        unsigned cursor=0;
        auto push=[&](uint64_t tag,uint64_t value){cells.at(cursor++)=tag<<61|value;};
        uint64_t start=7131098;
        if (priorPair) start=priorPair+(damage==23 ? 0:damage==24 ? PXIeCrossPostTicks-1:
                             priorRecords ? std::max(unsigned(PXIeCrossPostTicks),board.expectedPost):900000u);
        for (unsigned i=0;i<N;++i) {
            const uint64_t dt=i ? board.expectedPre+(N==16 ? 1024+i*64:21031+i*1024) :
                window ? firstDelay():
                board.expectedHoldoffTicks ? 316789u:N<4 ? (board.expectedPre==160000 && N==1 ? 266789u:316789u):span/64-8;
            const uint64_t ref=start+dt;
            push(2,start);push(3,ref);push(7,ref);
            push(5,((ref+3)<<12)|((i%16)<<8)|0xab);
            push(4,dt+board.expectedPost+1);
            if (i+1<N && board.expectedHoldoffTicks) {
                const unsigned next=board.expectedPre+(N==16 ? 1024+(i+1)*64:21031+(i+1)*1024);
                start=ref+board.expectedHoldoffTicks-next-unsigned(damage==17 && i+2==N);
            } else start=ref+board.expectedPost+4999;
        }
        for (unsigned i=5;i<cursor;i+=5) std::swap(cells[i-1],cells[i]);
        if (damage==9) cells.back()=0;
        if (damage==10) ++cells[5*N-3];
        if (damage==11) cells[4]=cells[0];
        if (damage==12) cells[N==1 ? 4:5]=4ull<<61|100;
        if (damage==13) cells[5*N-2]+=1ull<<38;
        unsigned words=cursor-(damage==14);
        for (unsigned j=0;j<words;++j) pxie::putLE64(data[0]+8*j,cells[j]);
        if (damage==15) {pxie::putLE64(data[0]+8*words,cells[0]);++words;}
        reg(a)=v-8*words;
        reg(0x22a0)=8*words;
    }
};

struct SegmentWave : WaveBus {
    bool second=false;
    uint64_t center=0;
    unsigned corrupt=0;
    void MemoryWrite32(unsigned b,unsigned a,uint32_t value) {
        WaveBus::MemoryWrite32(b,a,value);
        if (a!=0x21088 || value!=16 || fault) return;
        const uint64_t span=stride/8;
        for (unsigned j=0;j<initial/8;++j) {
            const uint64_t pos=j+seek/8;
            const int64_t relative=int64_t((pos+span/2-center)&(span-1))-int64_t(span/2);
            pxie::putLE64(data[0]+8*j,PassiveWave::sample(second,!second,slot,relative,true));
            // Keep the word valid and change one bit of the 10-bit code.
            if (corrupt && initial==PXIeWaveBytes && j+1==corrupt) data[0][8*j]^=0x40;
        }
    }
};
