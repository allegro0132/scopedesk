#pragma once
#include "record_bus.hpp"
#include "../Driver/Trigger/CrossTrigger.hpp"

namespace cross = topaz::cross;
namespace trig = topaz::trigger;
template<bool Source>
struct SyncBus: RecordBus {
    unsigned fault=0,muxWrites=0,txWrites=0,halfPulse=0,received=0;
    unsigned fired=0,notices=0;
    uint64_t epoch=0;
    SyncBus() {
        time=Source ? 1024000 : 1000000;
        liveMode=blockMode=crossMode=true; waits={3};
        reg(0x201f8)=0xc03; reg(0x2024c)=2; reg(0x2160)=1; reg(0x2260)=2;
        reg(trig::rx)=2;
    }
    uint64_t incoming[16]={1033782,1043981,UINT64_MAX,UINT64_MAX,UINT64_MAX,UINT64_MAX,UINT64_MAX,UINT64_MAX,
                           UINT64_MAX,UINT64_MAX,UINT64_MAX,UINT64_MAX,UINT64_MAX,UINT64_MAX,UINT64_MAX,UINT64_MAX};
    void delayUS(uint32_t us) {
        assert(cmd==2 && (us==100 || us==500 || us==1000 || (!Source && us==750)));
        time+=fault==9 && arm && (us==1000 || (!Source && us==500)) ? 230000 : us;
    }
    void ConfigurationWrite16(unsigned a,uint16_t v) {
        assert(v==0 || v==2);
        RecordBus::ConfigurationWrite16(a,v);
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        RecordBus::MemoryRead32(b,a,v);
        if (*v==UINT32_MAX) return;
        if (a==trig::rx && muxWrites) *v=0x3c076+(muxWrites==2);
        if (a==trig::mux) *v=0;
        if (a==trig::tx) {
            if (fault==1 && !muxWrites) *v=0x2322;
            if (fault==2 && muxWrites==2 && !txWrites) *v=0x109;
            if (fault==3 && txWrites==1) *v=0x2000;
            if (fault==4 && txWrites==3) *v=0x2322;
        }
        if (a==0x201a0 && arm) {
            const auto dt=time-epoch;
            unsigned level=3;
            if (dt>1000) level=5;
            if (!Source && fault!=5) {
                assert(expectedSlots<=sizeof(incoming)/sizeof(incoming[0]));
                if (received<expectedSlots && time>=incoming[received]) { ++received; fired=unsigned(time); }
            }
            if (received && fault!=5) {
                if (time<fired+1050) level=6;
                else if (received==expectedSlots) level=10;
                else level=time<fired+2100?3:5;
            }
            if (fault==6 && dt>=3100) level=10;
            if (fault==7 && dt>=3100) level=32;
            if (fault==8) level=3;
            if (fault==10 && dt>=2200) level=6;
            *v=level;
        }
        if (a==0x201f8 && fault==11 && armed) *v|=0x100;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(b==7 && cmd==2 && available && a!=0x24800 && a!=0x26800);
        if (a==trig::tx) {
            assert(Source && txWrites<3 && muxWrites==2);
            assert(v==(txWrites==0 ? cross::enabled : (txWrites==1 ? cross::disabled : 0u)));
            if (txWrites==0) assert(!arm && reg(trig::rx)==cross::exported);
            ++writes; ++txWrites; reg(a)=v; return;
        }
        if (a==trig::mux) {
            assert(muxWrites<3 && v==(muxWrites==0 ? 15u : muxWrites==1 ? trig::activeMux : 0u));
            ++writes; ++muxWrites; reg(a)=v; return;
        }
        if (a==trig::rx) {
            if (v==0x10000) {
                assert(!Source && select==3 && !arm); ++select;
            } else if (v==0x18100) {
                assert(Source && select==4 && !arm && muxWrites==1);
            } else if (v==trig::selected) {
                assert(!Source && select==4 && !arm && muxWrites==1);
            } else if (v==cross::exported) {
                assert(Source && select==4 && muxWrites==2);
                if (arm) { assert(halfPulse==1 && txWrites==1); halfPulse=0; }
            } else if (v==0x454100) {
                assert(Source && txWrites==1 && arm && !latched && !halfPulse && received<2);
                ++received; ++halfPulse; fired=unsigned(time);
            } else {
                RecordBus::MemoryWrite32(b,a,v);
                return;
            }
            ++writes;reg(a)=v;return;
        }
        RecordBus::MemoryWrite32(b,a,v);
        if (a==0x20184 && v==1) epoch=time;
        if (a==0x21098 && v==1 && armed) {
            reg(0x2109c)=received==expectedSlots ? 0 : 10240000;
            reg(0x210a4)=fault==12 ? 3 : received;
        }
    }
};

