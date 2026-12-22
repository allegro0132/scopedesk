#pragma once
#include "tomic_coupled_bus.hpp"

struct ListenerBus: ReceiverBus {
    AnalogBus serial;
    unsigned settling=0;
    ListenerBus() {
        reg(0x2160)=1; reg(0x2260)=2;
        for (unsigned j=0;j<16;++j) reg(0x2058+256*j)=2;
    }
    PXIeBarrier enter{},retire{};
    PXIeBarrier *entrance=&enter,*exitGate=&retire;
    uint64_t canEnter=0,canRestore=0;
    unsigned activity=0,seen=0,idleChecks=0,issue=0;
    const void *preview=nullptr;
    void delayUS(unsigned us) {
        if (!cmd && us==200) {
            const bool tail=PXIeWaiting(exitGate)>0;
            if (tail) {
                uint64_t header[144];
                std::memcpy(header,preview,sizeof header);
                const unsigned delta=header[0]==topaz::dma::pair(PXIeStampAPI,PXIeJointEightMarker) ? 8 :
                    header[0]==topaz::dma::pair(PXIeStampAPI,PXIeJointSixteenMarker) ? 24:0;
                assert(header[1]==457 && header[2]==3 && header[64] && header[75+delta] &&
                       header[76+delta]<=time && header[28]<=time && header[80+delta]==0);
                assert(!board.arm && seen && seen==activity && !installed);
            } else assert(!board.armed && !grants && !installed && !startedOnce);
            time=std::max(time+us,tail ? canRestore:canEnter);
            if (issue==(tail?6u:3u)) return;
            auto p=tail ? exitGate:entrance;
            if (issue==(tail?7u:4u)) PXIeCancel(p);
            else if (issue==(tail?8u:5u)) p->waiting++;
            else assert(PXIeAnswer(p,PXIeWaiting(p)));
            return;
        }
        if (cmd==2 && us>=6650) {
            assert(!board.arm && (us==6650 || us==10000 || us==10650 || us==30650 || us==40650 || us==40600 || us==10600 || us==30600));
            time+=us-(issue==11 && serial.selectors==2);
            return;
        }
        ReceiverBus::delayUS(us);
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        ReceiverBus::MemoryRead32(b,a,v);
        if (a==0x20e58 && settling) {--settling;*v=0;}
        if (a==0x20a30) {
            ++idleChecks;
            if (issue==1 && idleChecks==1) *v=0x130;
        }
        if (a==0x20e58 && ((issue==2 && serial.sent==2) ||
                            (issue==9 && serial.selectors==4))) *v=0;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(a!=trig::tx && a!=0x20a30 && a!=0x20a34);
        if ((a==0x20e54 || a==0x20e60 || a==0x20e5c) &&
                v!=0x02021710 && v!=(0x810180|PXIeADCMode) && v!=(0x811180|PXIeADCMode)) {
            assert(b==7 && cmd==2 && !board.arm);
            ++activity;
            if (a==0x20e54 && v==0x065a1701 && serial.selectors==4) {
                assert((serial.low&0xffff)==0x8000 && (serial.low>>17)==12);
                serial.codes[(serial.low>>16)&1]=0x8000;
                ++serial.sent;
            } else {
                if (serial.selectors<3) assert(board.reg(0x2024c)==16);
                serial.reg(0x2024c)=16;
                serial.serial(a,v);
            }
            // Reproduce the 276 status reads observed for 20 commands on v118.
            if (a==0x20e54) settling=serial.sent==20 ? 8:12;
            return;
        }
        if (a==0x20184 && v==1) {
            assert(serial.selectors==3 && serial.source==0xa0 && idleChecks==2 && activity &&
                   PXIeWaiting(entrance) && PXIeReleased(entrance)==PXIeWaiting(entrance));
            seen=activity;
        }
        ReceiverBus::MemoryWrite32(b,a,v);
    }
};
