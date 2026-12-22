#pragma once
#include <array>
#include "cross_event_bus.hpp"
#include "passive_bus.hpp"
#include "../Driver/Tomic/TomicManual.hpp"

namespace manual=analog::manual;
struct ManualBus final:CrossBus<false> {
    AnalogBus serial;
    uint64_t epochOffset=0;
    unsigned oldBytes=64,oldReceiver=0x3c076,oldRecords=2;
    void repeat(unsigned completed) {
        epochOffset=uint64_t(completed)*2000000;
        expectedIdle=reg(0x24800)=completed==2 ? 0x40402:0x402;
        reg(0x2160)=0x1000c001;
        reg(0x2260)=0x1000c002;
    }
    unsigned returnKey=0,changed=0,delayBefore=0,shortReturn=0;
    bool activeChange() const {return returnKey && board.arm && board.pulses==2 && serial.selectors==3;}
    unsigned held[2]{};
    unsigned statusReads=0,badRead=0,xorBits=1;
    unsigned routeReads=0,idle=0,issue=0,masters=0,delays=0,sentAtArm=0;
    unsigned slots,damage=0;
    unsigned reported14=0,waitingReads=0;
    explicit ManualBus(unsigned mv,unsigned mhz,unsigned n=2):slots(n) {
        assert(n==2 || n==4 || n==8 || n==16);
        board.expectedSlots=n;
        extent=n*128;
        board.incoming[0]=board.incoming[1]=UINT64_MAX;
        serial.spanMV=mv;
        serial.bandMHz=mhz;
    }
    void delayUS(unsigned us) {
        if (cmd==2 && serial.loadMask && !board.arm && us>=1000) {
            assert(!board.arm && !returnKey &&
                   (us==1000 || us==10000 || us==6650 || us==6050 || us==2050 || us==2650 ||
                    us==40050 || us==30050 || us==10050 || us==40650 || us==30650 || us==10650 ||
                    us==40600 || us==30600 || us==10600 || us==40000 || us==30000 ||
                    us==42650 || us==32650 || us==12650 || us==42050 || us==32050 || us==12050));
            ++delays;
            time+=us-(issue==9 && delays==2);
        } else if (cmd==2 && returnKey && us==30000) {
            assert((!board.arm && !board.pulses) || activeChange());
            ++changed;
            time+=us-(changed==shortReturn);
        } else if (cmd==2 && us>=6650) {
            assert(!board.arm && (us==6650 || us==10000 || us==10650 || us==30650 || us==40650 || us==40600 || us==10600 || us==30600));
            ++delays;
            time+=us-(issue==9 && delays==2);
        } else if (cmd==2 && board.arm && issue==10) time+=30000;
        else if (damage==18 && cmd==2 && board.arm && board.received+1==slots && us==1000)
            time+=(slots==4 ? 11500:slots==8 ? 5000:2150);
        else CrossBus::delayUS(us);
    }
    void ConfigurationWrite16(unsigned a,uint16_t v) {
        if (v==6) {
            assert(board.pulses==slots && board.received==slots && idle==slots+1 && serial.sent==sentAtArm+(returnKey?3:0));
            ++masters;
        }
        CrossBus::ConfigurationWrite16(a,v);
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        if (a==0x20a30 || a==0x20a34) {
            assert(b==7 && cmd==2);
            if (a==0x20a30) ++idle;
            *v=issue==idle && idle<=4 ? 0x130u : 0u;
            return;
        }
        CrossBus::MemoryRead32(b,a,v);
        if (*v==UINT32_MAX) return;
        if (a==0x201a0 && board.arm) {
            const unsigned n=board.received;
            const unsigned bit=n ? 1u<<(n-1):0u;
            if (*v==5) ++waitingReads;
            if (damage==18 && slots==16 && n>0 && n<16 && !(reported14&bit)) {
                assert(*v==6);
                *v=14;
                reported14|=bit;
            }
            if ((damage==23 && !n) || (damage==24 && n==1) ||
                (damage==26 && n==slots) || (damage==27 && !n && waitingReads==2)) *v=14;
            if (damage==25 && n==1) {
                if (!reported14) {reported14=1;*v=14;}
                else time+=1000;
            }
            if (damage==28 && n==1) *v=15;
            if (damage==29 && n==1 && !reported14) {reported14=1;*v=14;}
            if (damage==30 && n==1) *v=reported14++ ? 10:14;
        }
        if (epochOffset && a==0x22a0 && !startedOnce) *v=oldBytes;
        if (epochOffset && a==trig::rx && !board.armed && !serial.selectors) *v=oldReceiver;
        if (epochOffset && a==0x210a4 && !board.armed) *v=oldRecords;
        if (a==trig::rx && serial.selectors==3 && !board.armed) {
            ++routeReads;
            *v=issue==15 ? 2:issue==16 ? 0x18000:issue==17 ? 0x3c076:
               issue==18 && routeReads==2 ? 0x3c077:3;
        }
        if (issue==19 && routeReads==2 && a==trig::mux) *v=15;
        if (issue==20 && routeReads==1 && a==trig::tx) *v=0x2322;
        if (a==trig::rx && board.armed && !board.arm) *v=0x3c076;
        if (a==0x2109c && board.arm && board.received<slots) {
            const auto t=board.received ? board.fired+1050 : board.epoch;
            *v=issue==5 ? 64u : uint32_t(time-t)*10000u;
            *v&=~63u;
        }
        if (a==0x210a4 && board.arm && issue==6) *v+=1;
        if (board.arm && board.received+1==slots) {
            if (damage==1 && a==0x201a0) *v=10;
            if (damage==2 && a==0x201f8) *v|=0x100;
            if (damage==3 && a==0x210a4) ++*v;
            if (damage==4 && a==0x2109c) *v=2u*PXIeCrossStride/slots-PXIeStreamGuard;
            if (damage==5 && a==0x201a0) *v=3;
            if (damage==6 && a==0x2109c) *v=64;
            if (damage==7 && a==0x201a0) time+=45000;
        }
        if (board.received==slots && a==0x210a4 &&
            ((damage==8 && board.arm && confirmations==2) || (damage==9 && !board.arm))) --*v;
        if (a==0x201a0 && board.arm && issue==7) *v=10;
        if (a==0x201f8) {
            if (serial.selectors==3) *v&=~serial.loadMask;
            if (board.arm && issue==8) *v|=0x100;
            if (++statusReads==badRead) *v^=xorBits;
        }
        if (a==0x20e58 && issue==11 && serial.sent==3) *v=0;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(a!=0x20a30 && a!=0x20a34 && a!=trig::tx && a!=trig::mux &&
               a!=0x20e20 && a!=0x20e00 && a!=0x24800);
        if (a==trig::rx) {
            assert(b==7 && cmd==2 && !board.latched);
            board.time=time;
            const auto count=board.pulses;
            board.RecordBus::MemoryWrite32(b,a,v);
            if (board.pulses>count) {
                assert(count<slots && board.received==count && idle==count+2);
                board.incoming[count]=time;
            }
            time=board.time;
            return;
        }
        if ((a==0x20e54 || a==0x20e60 || a==0x20e5c) && board.adc>=1 &&
            v!=0x02021710 && v!=(0x810180|PXIeADCMode) && v!=(0x811180|PXIeADCMode)) {
            assert(b==7 && cmd==2 && (!board.arm || activeChange()));
            if (activeChange() && a==0x20e54) {
                if (serial.sent==sentAtArm) {
                    assert(v==0x065a1701 && ((serial.low>>16)&1)==(returnKey==PXIeReturnB));
                    time+=delayBefore;
                } else if (serial.sent==sentAtArm+1) {
                    assert(v==(0x0f422410u+((returnKey==PXIeReturnB)<<18)));
                } else {
                    assert(serial.sent==sentAtArm+2 && v==0x025e0701 && serial.low==10);
                }
            }
            serial.reg(0x2024c)=16;
            if (a==0x20e54 && v==0x065a1701 && serial.selectors==4) {
                assert((serial.low&0xffff)==0x8000 && (serial.low>>17)==12);
                serial.codes[(serial.low>>16)&1]=0x8000;
                ++serial.sent;
            } else serial.serial(a,v);
            return;
        }
        if (a==0x20184 && v==1) {
            assert(idle==1 && serial.selectors==3 && serial.source==0xa0);
            for(unsigned i=0;i<2;i++) held[i]=serial.codes[i];
            sentAtArm=serial.sent;
        }
        if (a==0x26810 && slots!=2) {
            assert(board.latched && board.arm && board.received==slots && confirmations==2);
            assert(cmd==6 && !reg(a) && enabled && v==8*(5*slots+1) && ++grants==1);
            assert(masters==1 && sentAtArm==serial.sent && !returnKey && !scenario && !fault);
            std::array<uint64_t,66> cells{};
            unsigned pos=0;
            uint64_t t=(1ull<<53)-500001;
            for (unsigned i=0;i<slots;++i) {
                // Force a slot-boundary split in the last record.
                const uint64_t dt=(i+1==slots && damage==18) ? 2u*PXIeCrossStride/slots/64-9:
                    (i ? 335000+i*197:328125);
                const uint64_t ref=t+dt;
                cells[pos++]=(2ull<<61)|t;
                cells[pos++]=(3ull<<61)|ref;
                cells[pos++]=(7ull<<61)|ref;
                cells[pos++]=(4ull<<61)|(dt+170001);
                t=ref+171987;
            }
            if (damage==10) ++cells[pos-2];
            if (damage==11) cells[pos-1]=(4ull<<61)|1;
            if (damage==12) cells[pos-4]=cells[0];
            if (damage==13) std::swap(cells[pos-4],cells[pos-3]);
            if (damage==14) cells[pos-3]=0;
            if (damage==15) cells[pos-3]=(5ull<<61)|777;
            if (damage==16) --pos;
            if (damage==17) {cells[pos]=cells[0];++pos;}
            if (damage==19) {
                for (unsigned i=pos-4;i<pos-1;++i) cells[i]+=50000000;
            }
            if (damage==20) {
                cells[pos-4]+=145000;
                cells[pos-1]-=145000;
            }
            for (unsigned i=0;i<pos;++i) pxie::putLE64(data[0]+i*8,cells[i]);
            reg(a)=v-pos*8;
            reg(0x22a0)=pos*8;
            return;
        }
        CrossBus::MemoryWrite32(b,a,v);
        if (a==0x26810 && !fault && !scenario) {
            assert(v==88 && board.pulses==2 && masters==1 && sentAtArm+(returnKey?3:0)==serial.sent);
            constexpr uint64_t fields[]={10000,338125,338125,498126,530000,865000,865000,505001};
            constexpr unsigned tags[]={2,3,7,4};
            for (unsigned i=0;i<8;++i) {
                uint64_t value=fields[i]+(tags[i%4]==4 ? 0:epochOffset);
                if (issue==12 && i==5) value++;
                if (issue==13 && i==7) value=5;
                if (issue==14 && i==4) value=400000;
                pxie::putLE64(data[0]+i*8,(uint64_t(tags[i%4])<<61)|value);
            }
        }
    }
};
