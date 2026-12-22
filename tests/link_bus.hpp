#pragma once
#include "../Driver/DMA/DMALink.hpp"
#include <cassert>
#include <cstdio>
#include <cstring>
#include <vector>
using namespace topaz::dma;
using namespace topaz::dma::link;

struct LinkBus {
    // Each fresh DMA mapping can assign a different address to the same buffer.
    unsigned input=0x34444000, list=0x34220000, head=0x34228000;
#ifdef PXIE_TEST_EIGHT
    uint8_t data[3][PXIeEightBufferBytes]{};
#elif defined(PXIE_TEST_LARGE)
    uint8_t data[3][PXIeLargeBufferBytes]{};
#elif defined(PXIE_TEST_BULK)
    uint8_t data[3][PXIeBulkBufferBytes]{};
#else
    uint8_t data[3][PXIeWaveBufferBytes]{};
#endif
    std::vector<uint32_t> mem = std::vector<uint32_t>(0x40000/4);
    uint16_t cmd=0;
    uint64_t time=0;
    unsigned engineNumber=1, chan=0x2100, extent=page;
    bool verifyDoubleHead=false,verifyBulkHead=false;
    bool ioMasterGate=false, queuedWithoutCredit=false;
    unsigned expectedIdle=waveOff;
    bool wide=false, skipReady=false, noMA=false, noNext=false;
    bool live=true, hung=false, noReady=false, stale=false, preHigh=false;
    unsigned n=0, fail=0, cfg=0, badCfg=0, io=0, gone=0, writes=0, lost=0;
    unsigned invalid=0, stampBad=0, corrupt=0, completed=0, prepared=0;
    unsigned mode=0, direction=0, overlap=0, offline=0;
    bool startedOnce=false, stoppedOnce=false, installed=false;
    std::vector<unsigned> config;
    uint32_t &reg(unsigned a) { return mem[a/4]; }
    LinkBus() {
        reg(0)=0xc0107ad0; reg(0x10ac)=0x76d01093; reg(0xc)=0x50489030;
        reg(0x10)=0x02090004;reg(0x1c)=0x2000; reg(0x100)=0x20091;
        reg(0x448)=0x20;reg(0x20000)=0x4f68696f;reg(0x20010)=0x728;
        reg(0x20e00)=PXIeClockControl;reg(0x20e04)=0x10211;reg(0x20e08)=0x80000440;
        reg(0x21030)=0xd3;reg(0x20100)=0x8e0;reg(0xa4)=0x19990010;
        reg(0x24800)=waveOff;reg(0x26800)=stampOff;
        for (unsigned i=0; i<16; ++i) {
            reg(0x2054+i*256)=0x02f361ef;
            reg(0x2058+i*256)=0xf4000000+(i%2?1:2);
            reg(0x2060+i*256)=0x9fb55000+i;
        }
    }
    uint64_t nowUS() { return time; }
    bool online() { return live && (!offline || io<offline); }
    void pause() { time+=30; }
    void ConfigurationRead16(unsigned a,uint16_t *v) {
        assert(a==4);
        *v=cmd;
    }
    void ConfigurationWrite16(unsigned a,uint16_t v) {
        assert(a==4 && (v==0 || v==2 || v==6));
        if (v==6) {
            assert(cmd==2 && installed && reg(chan+0x48)==(wide?head:list) && reg(chan+0x50)==32);
            if (ioMasterGate && engineNumber==1)
                assert((reg(0x24800)&~empty)==0x401 && stampIdle(reg(0x26800)));
            else assert(reg(0x24800)==expectedIdle && reg(0x26800)==(queuedWithoutCredit ? 0x40101u : ioMasterGate ? 0x401u : stampOff));
            for (unsigned i=0; i<16; ++i) {
                assert((reg(0x2058+i*256)&3)==2);
                assert((reg(0x2054+i*256)&controlMask)==2);
            }
            assert(prepared==(wide?3u:2u) && !completed);
            assert(reg(0xa4)==(ioMasterGate?ioMaster:(wide?modeLA:originalMode)));
        }
        config.push_back(v);
        if (++cfg!=badCfg) cmd=v;
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        assert(b==7 && (cmd&2) && a<0x40000 && !(a&3));
        time+=3;
        *v=reg(a);
        if (++io==gone) *v=UINT32_MAX;
        if (a==0x26800 && io>=stampBad && stampBad) *v|=0x100;
    }
    void MemoryWrite64(unsigned b,unsigned a,uint64_t v) {
        assert(b==7 && a==chan+0x48 && cmd==2 && (!v || v==(wide?head:list)));
        if (v) assert(!installed && !startedOnce);
        if (++writes==lost) return;
        installed=v!=0;
        reg(a)=uint32_t(v);
        reg(a+4)=0;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(b==7 && (cmd&2));
        bool drop=++writes==lost;
        if (wide && a==0xa4) {
            assert(cmd==2 && (v==modeMA || v==modeLA || v==originalMode || (ioMasterGate&&v==ioMaster)));
            if (!(ioMasterGate && v==modeLA && stoppedOnce))
                for (unsigned i=0; i<16; ++i) assert((reg(0x2058+i*256)&3)==2);
            if (!drop) reg(a)=v;
            return;
        }
        if (a==chan+0x50) {
            assert(cmd==2 && (v==0 || v==32));
            if (!drop) reg(a)=v;
            return;
        }
        assert(a>=0x2054 && a<=0x2f58 && ((a&255)==0x54 || (a&255)==0x58));
        if (cmd==2) {
            if ((a&255)==0x54) {
                assert(v==1 || v==2);
                if (drop) return;
                reg(a)=0x10000000|v;
                reg(a+12)=((a-0x2054)/256) | ((stale||preHigh) ? ready : 0);
            } else {
                assert(v==2);
                if (!drop) reg(a)=0x10000000|2;
            }
            return;
        }
        assert(cmd==6 && a==chan+0x58 && (v==5 || v==2));
        if (v==5) {
            assert(installed && !startedOnce && prepared==(wide?3u:2u) && !completed);
            startedOnce=true;
            if (drop) return;
            reg(chan+0x58)=1;
            reg(chan+0x60)=engineNumber|((noReady||skipReady)?0:ready);
            if (mode==1) reg(chan+0x60)|=err;
            if (mode==2) reg(chan+0x60)|=last;
            if (mode==3) reg(chan+0x60)|=done;
            if (mode==4) reg(chan+0x60)^=1;
            if (!stale && !noReady) {
                installed=false; // Link processor has consumed the end-of-list header.
                reg(chan+0x38)=noMA ? 0 : input;
                reg(chan+0x48)=wide&&!noNext ? list : 0;
                reg(chan+0x50)=wide&&!noNext ? 48 : 0;
            }
        } else {
            assert(startedOnce && !stoppedOnce);
            stoppedOnce=true;
            if (drop || hung) return;
            reg(chan+0x58)=2;
            reg(chan+0x60)=done|last|engineNumber;
            if (mode==5) reg(chan+0x60)|=err;
            if (mode==6) reg(chan+0xa0)=1;
            if (mode==7) reg(chan+0xa4)=1;
        }
    }
    uint32_t allocate(unsigned i,bool links,Mapping &m) {
        assert(!cmd && i<(wide?3u:2u) && links==bool(i));
        if (++n==fail) return 0x10;
        m.bytes=data[overlap==1 ? 0 : i];
        return 0;
    }
    uint32_t prepare(unsigned i,Mapping &m) {
        assert(!cmd && m.bytes==data[i]);
        if (++n==fail) return 0x11;
        m.prepared=true;
        ++prepared;
        m.count=invalid==i+1?2:1;
        m.flags=direction==i+1?3:(i?2:1);
        uint64_t addr=(!i||overlap==2)?input:((i==1||overlap==3)?list:head);
        if (invalid==i+3) addr+=128;
        if (invalid==i+5) addr+=1ull<<32;
        assert(m.capacity==((!i && extent>page) ? extent : page));
        m.parts[0]={addr,m.capacity};
        if (i && wide) {
            uint64_t h[4]={48,list,extent/2,input};
            uint64_t t[6]={1ull<<63,0,extent/4,input+extent/2,extent/4,input+extent*3/4};
            if (verifyBulkHead) {
                assert((extent==524288 || extent==2097152 || extent==8388608) && engineNumber==1 && !verifyDoubleHead);
                h[2]=extent-2048;
                t[2]=t[4]=1024;
                t[3]=input+extent-2048; t[5]=input+extent-1024;
            } else if (verifyDoubleHead) {
                assert(extent==65536 && engineNumber==1);
                h[2]=63488;
                t[2]=t[4]=1024;
                t[3]=input+63488; t[5]=input+64512;
            }
            assert(!memcmp(m.bytes, i==1?t:h, i==1?48:32));
            for (unsigned j=i==1?48:32; j<page; ++j) assert(!m.bytes[j]);
        } else if (i) {
            uint64_t expected[4]{1ull<<63,0,page,input};
            assert(!memcmp(m.bytes,expected,32));
            for (unsigned j=32; j<page; ++j) assert(!m.bytes[j]);
        }
        return 0;
    }
    uint32_t complete(unsigned i) {
        assert(cmd==0 && (!startedOnce || stoppedOnce) && !installed);
        assert(i==prepared-completed-1);
        ++completed;
        if (corrupt==i+1) data[i][i?31:(extent>page?extent:page)-1]^=1;
        return ++n==fail?0x12:0;
    }
};
