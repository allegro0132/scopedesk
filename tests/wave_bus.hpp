#pragma once
#include "link_bus.hpp"
#include "../Driver/DMA/DMAWave.hpp"

struct WaveBus : LinkBus {
    unsigned initial=Wave::limit, payloadBytes=Wave::limit, stride=PXIeRecordStride;
    unsigned grants=0, issues=0, stops=0, starts=0, fault=0;
    unsigned seeks=0, resets=0, routes=0, readsTTC=0;
    bool noEcho=false, finalEmpty=true;
    uint32_t seekStatus=0xd3, confirmStatus=0, endStatus=0xd3;
    unsigned readyReads=0, slot=0, busyReads=0, seek=PXIeWaveSeekBytes;
    WaveBus() {
        wide=true; ioMasterGate=true; extent=Wave::extent;
        reg(0x2160)=0x1000c001; reg(0x2260)=0x1000c002;
        for (unsigned i=0;i<16;++i) reg(0x2058+i*256)=2;
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        LinkBus::MemoryRead32(b,a,v);
        if (*v==UINT32_MAX) return;
        if (a==0x21030 && seeks==3 && *v==0xd3) {
            ++readyReads;
            *v=stops ? endStatus : (confirmStatus && readyReads==busyReads+2 ? confirmStatus : seekStatus);
            if (!stops && readyReads<=busyReads) {
                assert(cmd==2 && !grants && !issues && !starts);
                *v=0xc7;
            }
            if (fault==22 && readyReads==2) *v=0x1b;
            if (fault==23 && readyReads==1) *v=0x53;
            if (fault==24 && readyReads==2) time+=11000;
        }
        if (fault==1 && a==0x21030 && seeks==3) *v|=4;
        if (fault==2 && a==0x24800 && resets==1 && !startedOnce) *v&=~0x400;
        if (fault==3 && a==0x24810 && grants && !starts) *v=0;
        if (fault==4 && a==0x24810 && starts && !issues) *v=512;
        if (fault==5 && a==0x21a0 && starts && !issues) *v=8;
        if (fault==6 && a==0x24800 && issues && !stoppedOnce) *v|=8;
        if (fault==7 && a==0x2160 && issues && !stoppedOnce) *v|=err;
        if (fault==8 && a==0x21a0 && issues) *v=payloadBytes+1;
        if (fault==9 && a==0x24810 && issues && resets==1) *v=1;
        if (fault==10 && a==0x24800 && resets==2) *v=0;
        if (fault==11 && a==0x24904 && stoppedOnce) *v=0x1000;
        if (fault==12 && a==0x21030 && stops) *v=7;
        if (fault==13 && a==0x24818 && stops) *v=512;
        if (fault==14 && a==0x21a0 && issues && ++readsTTC==2) *v=0;
        if (fault==15 && a==0x21a0 && stoppedOnce) *v=0;
        if (fault==16 && a==0x26800 && issues && !stoppedOnce) *v=0x101;
        if (fault==17 && a==0x21a0 && issues && !stoppedOnce) time+=35000;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(b==7 && (cmd==2 || cmd==6));
        if (a<0x20000) {
            LinkBus::MemoryWrite32(b,a,v);
            return;
        }
        if (++writes==lost) {
            // The three seek registers and the two controller strobes are
            // write-only. Model a missing seek by a busy memory controller.
            if (a==0x2101c || a==0x21020 || a==0x21018) { ++seeks; reg(0x21030)|=4; }
            if (a==0x21088 && v==16) ++issues;
            if (a==0x21088 && v==32) reg(0x21030)|=8;
            return;
        }
        switch (a) {
        case 0x24904:
            assert(cmd==2 && (v==0 || v==0x1000));
            assert(!startedOnce || stoppedOnce);
            ++routes; break;
        case 0x24818:
            assert(cmd==2 && (v==0 || v==512));
            if (noEcho) return;
            break;
        case 0x24800:
            if (v==1) {
                assert(cmd==2 && !startedOnce);
                v=0x40401;
            } else if (v==0x200) {
                ++resets; v=0x40401;
            } else if (v==0 || v==4) {
                if (v==4) reg(0x24810)=0;
                v=0x40401;
            } else if (v==0x100) {
                assert(cmd==6 && startedOnce && !starts && grants==1 && !issues);
                ++starts; v=0x40101;
            } else {
                assert(v==2);
                v=finalEmpty?0x40402:0x402;
            }
            break;
        case 0x24810:
            assert(cmd==6 && v==initial && !grants && !starts && startedOnce && !issues);
            ++grants; break;
        case 0x2101c: assert(v==slot*stride && cmd==2 && seeks==0); ++seeks; break;
        case 0x21020: assert(v==(slot+1)*stride && cmd==2 && seeks==1); ++seeks; break;
        case 0x21018: assert(v==slot*stride+seek && cmd==2 && seeks==2); ++seeks; break;
        case 0x21088:
            if (v==16) {
                assert(cmd==6 && !issues && grants==1 && starts==1 && seeks==3);
                ++issues;
                if (fault==18) break;
                unsigned bytes=fault==19?512:initial;
                reg(0x21a0)=bytes;
                reg(0x24810)=initial-bytes;
                for (unsigned i=(fault==20?8:0);i<bytes;++i) data[0][i]=uint8_t(i*3);
                if (fault==21) data[0][payloadBytes]^=1;
            } else {
                assert(v==32 && cmd==2 && issues==1 && stoppedOnce);
                ++stops;
            }
            break;
        default: assert(false);
        }
        reg(a)=v;
    }
    Wave run() {
        Wave w;
        w.slot=slot;
        w.seek=seek;
        uint64_t block[16]{};
        assert(w.begin() && !w.begin() && !w.block(PXIeWaveFirst,block));
        Test t(this,7,*this,*this,w.bus,&w);
        t.run(true);
        unsigned accesses=io;
        t.run(true);
        assert(io==accesses && w.bus.finished && issues<=1 && grants<=1 && starts<=1 && stops<=1);
        assert(w.bus.reads==io && writes==w.bus.writes && routes<=2);
        assert(!w.block(PXIeWaveFirst-1,block) && !w.block(PXIeWaveLast+1,block));
        assert(w.block(PXIeWaveFirst,block)==w.ok());
        if (w.ok()) {
            assert(issues==1 && stops==1 && reg(0x24810)==0 && !cmd && stoppedOnce);
            assert((w.flags==Wave::success) && (w.bus.flags==0xeff) && w.bus.count==Wave::limit);
            assert(prepared==completed && completed==3 && w.bus.writes==79+routes);
            for (int i=PXIeWaveFirst;i<=PXIeWaveLast;++i) {
                assert(w.block(i,block));
                assert(!memcmp(block,&data[0][(i-PXIeWaveFirst)*128],128));
            }
        }
        if (w.bus.flags&retained) assert(completed==0 || fail);
        w.meta(block); assert(block[PXIeLinkFlags]>>32==w.ok());
        w.details(block); assert(block[0]>>32==(unsigned(w.ok())|(slot<<8)|((seek/128)<<16)) && block[15]==pair(Wave::limit,Wave::extent));
        return w;
    }
};
