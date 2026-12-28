#pragma once
#include "listener_bus.hpp"
#include "passive_bus.hpp"
#include "trim_bus.hpp"
#include "band_fixture.hpp"
#include "../Driver/Tomic/TomicJointInput.hpp"
namespace ji=analog::jointInput;

// A and B sample the same edge instants but use different epochs.
// Only A records a fine phase. Re-derive stops from the programmed trail.
static inline void pairedReferences(uint8_t *dst,uint64_t epoch,uint64_t arm,const uint64_t *edges,
                                  bool tdc,unsigned lead,unsigned trail,unsigned target) {
    unsigned n=0;
    auto put=[&](unsigned tag,uint64_t v) {pxie::putLE64(dst+8*n++,(uint64_t(tag)<<61)|v);};
    uint64_t start=ticks(arm)+epoch;
    for (unsigned i=0;i<target;++i) {
        const auto ref=ticks(edges[i])+epoch;
        assert(edges[i] && ref>=start+lead);
        put(2,start);put(3,ref);put(7,ref);
        if (tdc) put(5,((ref-19)<<12)|0x076);
        put(4,ref-start+trail+2);
        start=ref+trail+282;
    }
}

struct NaturalA : PassiveEvents {
    PXIeBarrier page[ji::tickets+1]{};
    unsigned tx=0,rx=0,mode=0,waits[2]{};
    bool echoMux=true;
    uint64_t armedAt=0,enabledAt=0,offAt=0,readyAt=0;
    uint64_t inputEdge[16]{};
    unsigned window=0;
    explicit NaturalA(const analog::Sweep &s,unsigned k,unsigned n,unsigned target=2):PassiveEvents(s.profile.rangeMV,k,s.profile.key()) {
        board.bandMHz=s.profile.bandMHz;
        assert((target==2 || target==4 || target==8 || target==16) && n<=target);
        board.expectedSlots=target;
        if (target>=4) extent=128*target;
        incoming=n;
    }
    void delayUS(unsigned us) {
        if (window && board.arm && !confirm && us==(window==1 ? 1250u:2500u)) {
            assert(cmd==2 && !grants && !installed && !masterStarts);
            board.time=time+=us;
            return;
        }
        if (cmd==2 && us==100 && tx==1 && PXIeWaiting(page+4)) {
            assert(!startedOnce && !grants && !installed && board.arm && !offAt);
            assert(!PXIeWaiting(page+1) && !PXIeReleased(page+1) && PXIeWaiting(page+4)<=board.expectedSlots);
            time+=us;
            if (mode==13) return;
            if (mode==14) return PXIeCancel(page+4);
            if (mode==15) {page[4].released=board.expectedSlots+1;return;}
            if (mode==16) {++page[4].waiting;return;}
            if (mode==17) {page[1].waiting=time;return;}
            if (mode==18) {page[0].released=0;return;}
            if (mode==19) {time+=8000;return;}
            if (mode==20) {page[5].waiting=1;return;}
            if (time-enabledAt>=(window ? (window==1 ? 102800u:202800u):44200u)) assert(PXIeAnswer(page+4,PXIeWaiting(page+4)));
            return;
        }
        if (cmd!=2 || us!=200) return PassiveEvents::delayUS(us);
        assert(!startedOnce && !grants && !installed && !board.reg(trig::tx));
        time+=us;
        const unsigned j=PXIeWaiting(page+1)!=0;
        assert(PXIeWaiting(page+j));
        if (j) {
            assert(tx==3 && rx==2 && offAt && board.arm &&
                   PXIeWaiting(page+4)==1+board.records);
        } else assert(!board.arm && !tx && rx==1 && !PXIeWaiting(page+4));
        if (++waits[j]==(j ? 80u:35u)) {
            if (mode==j*3+1) return;
            if (mode==j*3+2) return PXIeCancel(page+j);
            if (mode==j*3+3) {page[j].released=7;return;}
            if (!j) readyAt=time;
            if (mode==11 && j) ++page[4].waiting;
            assert(PXIeAnswer(page+j,PXIeWaiting(page+j)));
        }
    }
    void ConfigurationWrite16(unsigned a,uint16_t v) {
        if (v==6) assert(tx==3 && rx==2 && offAt && !board.reg(trig::tx) &&
            PXIeWaiting(page+1)==PXIeReleased(page+1) && PXIeWaiting(page+4)==board.expectedSlots+1);
        if (window || board.expectedSlots>=4) {
            if (v==6) {
                assert(!grants && confirm==2 && board.arm && board.latched && board.records==board.expectedSlots &&
                    !board.steps && board.reg(0x20e00)==analog::analogClock);
                ++masterStarts;
            }
            EventsBus::ConfigurationWrite16(a,v);
            board.cmd=cmd;
            return;
        }
        PassiveEvents::ConfigurationWrite16(a,v);
    }
    void MemoryRead32(unsigned bar,unsigned a,uint32_t *v) {
        if (window && a==0x201a0 && board.arm) {
            EdgeBus::MemoryRead32(bar,a,v);
            if (*v==UINT32_MAX || board.gone) return;
            const uint64_t spacing=board.expectedHoldoffTicks ? board.expectedHoldoffTicks*4ull/625:3500;
            const uint64_t first=std::min<uint64_t>(window==1 ? 45000:121000,
                (window==1 ? 91000:186000)-spacing*(board.expectedSlots-1));
            const auto dt=time-armedAt;
            *v=dt<1500 ? 3:5;
            while (board.records<incoming) {
                const uint64_t trigger=first+spacing*board.records;
                if (dt<trigger) break;
                inputEdge[board.records]=armedAt+trigger;
                assert(enabledAt && inputEdge[board.records]>enabledAt);
                if (dt-trigger<1600) {*v=6;break;}
                ++board.records;
                *v=board.records==board.expectedSlots ? 10:3;
            }
            return;
        }
        if (a==0x201a0 && board.arm && board.expectedSlots>=4) {
            EdgeBus::MemoryRead32(bar,a,v);
            if (*v==UINT32_MAX || board.gone) return;
            const auto elapsed=time-armedAt;
            const uint64_t spacing=std::max<uint64_t>(board.expectedSlots==16 ? 2250:3500,board.expectedHoldoffTicks*4ull/625);
            // External edges run on their own clock. A 500 us host poll can
            // observe a transition late, without delaying the next edge.
            const auto delay=uint64_t(board.expectedSlots>4 ? 2500:3900)+spacing*board.records;
            *v=elapsed<1700 ? 3:5;
            if (board.records<incoming && elapsed>=delay) {
                if (!inputEdge[board.records]) {
                    inputEdge[board.records]=board.expectedSlots>4 ? armedAt+delay:time;
                    assert(enabledAt && inputEdge[board.records]>enabledAt);
                }
                *v=6;
                if (time-inputEdge[board.records]>=1600) {
                    ++board.records;
                    *v=board.records==board.expectedSlots ? 10:3;
                }
            }
            if (mode==9 && !tx && *v==5) *v=6;
            return;
        }
        PassiveEvents::MemoryRead32(bar,a,v);
        if (*v==UINT32_MAX || board.gone) return;
        if (a==trig::mux && *v==analog::analogMux) {
            if (!echoMux || mode==21) *v=0;
            if (mode==22) *v=0x6000e;
        }
        if (mode==21 && a==trig::rx && *v==0x46) *v=0x47;
        if (a==trig::tx && ((mode==7 && tx==1) || (mode==8 && tx==3))) *v=1;
        if (a==0x201a0 && board.arm) {
            if (mode==9 && !tx && *v==5) *v=6;
            if (tx==1 && *v==5 && board.records==1 && board.expectedHoldoffTicks &&
                ticks(time)-ticks(inputEdge[0])<board.expectedHoldoffTicks) --slots;
            if (tx==1 && *v==6 && board.records<2 && !inputEdge[board.records]) inputEdge[board.records]=time;
        }
        if (mode==10 && a==0x210a4 && board.arm && !tx) *v=1;
        if (mode==12 && a==0x2109c && board.arm && !tx) *v=63;
        if (window && a==0x2109c && board.armed && board.records<board.expectedSlots && time-armedAt>=90000)
            *v=window==1 ? 1000000000:2000000000;
    }
    void MemoryWrite32(unsigned bar,unsigned a,uint32_t v) {
        if (a==trig::rx && (v==co::routedRX || (rx==1 && v==analog::analogRx))) {
            assert(cmd==2 && !installed && !board.reg(trig::tx));
            if (!rx) assert(!board.arm && !tx && board.reg(trig::rx)==analog::analogRx);
            else assert(!tx || tx==3);
            ++rx;
            board.reg(a)=v;
            return;
        }
        if (a==trig::tx) {
            assert(cmd==2 && !installed && tx<3 && rx==1 && board.arm);
            assert(v==(tx==0 ? cross::enabled:tx==1 ? cross::disabled:0u));
            assert(readyAt && armedAt>=readyAt);
            if (mode==18 && tx>0) assert(PXIeWaiting(page) && !PXIeReleased(page));
            else assert(PXIeWaiting(page)==PXIeReleased(page));
            if (!tx) {
                assert(!board.records && !board.steps && board.reg(trig::rx)==co::routedRX);
                enabledAt=time;
            }
            if (tx==2) offAt=time;
            ++tx;
            board.reg(a)=v;
            return;
        }
        if (a==0x26810 && (window || board.expectedSlots>=4)) {
            assert(cmd==6 && confirm==2 && board.arm && board.latched && board.records==board.expectedSlots &&
                !reg(a) && enabled && v==40*board.expectedSlots+8 && ++grants==1 && prepared==3 && !completed);
            pairedReferences(data[0],100000,armedAt,inputEdge,true,board.expectedPre,board.expectedPost,board.expectedSlots);
            reg(a)=8;
            reg(0x22a0)=40*board.expectedSlots;
            return;
        }
        PassiveEvents::MemoryWrite32(bar,a,v);
        if (a==0x20184 && v==1) armedAt=time;
        if (a==0x26810 && !fault) stamp(data[0],100000,armedAt,inputEdge[0],inputEdge[1],true,board.expectedPre,board.expectedPost);
    }
};

// A separate physical clock and latch implementation. The two time
// origins differ by design, and both test machines can reject bad peers.
struct NaturalB : ListenerBus {
    unsigned window=0;
    unsigned entry=457, waitGrants=0;
    uint64_t lineRemoved=0;
    PXIeBarrier gates[ji::tickets+1]{};
    unsigned problem=0,grantsIssued=0,statusReads=0,badRead=0,xorBits=1;
    uint64_t enforceAt=0,stopAt=0;
    bool prepared=false;
    explicit NaturalB(unsigned count,unsigned target=2) {
        assert((target==2 || target==4 || target==8 || target==16) && count<=target);
        board.expectedSlots=target;
        if (target>=4) {
            extent=128*target;
            num=4*target;
            return;
        }
        board.incoming[0]=count ? time+4500:UINT64_MAX;
        board.incoming[1]=count==2 ? time+8000:UINT64_MAX;
        stopAt=time+(count==2 ? 14000:46000);
    }
    void delayUS(unsigned us) {
        if (cmd==2 && serial.loadMask && (us==1000 || us==42650 || us==42050 || us==40050 || us==30050 ||
            us==10050 || us==32650 || us==12650 || us==32050 || us==12050 || us==40000 || us==30000 ||
            us==2650 || us==2050 || us==6050)) {
            assert(!board.arm && !installed && (serial.selectors==4 || (!grants && !startedOnce)));
            time+=us;
            return;
        }
        if (prepared && !cmd && us==200) {
            const bool tail=PXIeWaiting(gates+3)!=0;
            auto p=tail ? gates+3:gates+2;
            if (tail) {
                assert(seen && activity==seen && !installed && !board.arm && preview);
                uint64_t header[144]{};
                std::memcpy(header,preview,sizeof header);
                assert(header[1]==entry && header[11]==board.received && header[80]==0 && header[64]);
            } else assert(!board.armed && !grants && !installed);
            time=std::max(time+us,tail ? canRestore:canEnter);
            if (problem==(tail ? 17u:16u)) PXIeCancel(p);
            else assert(PXIeAnswer(p,PXIeWaiting(p)));
            return;
        }
        if (cmd==2 && us==200) {
            assert(!installed && !grants && !startedOnce && !reg(0x26810));
            assert(PXIeWaiting(gates+1)==PXIeWaiting(gates) && PXIeReleased(gates)==PXIeWaiting(gates));
            assert(PXIeWaiting(gates+4)==1+board.received);
            if (board.received<board.expectedSlots) {
                // A falling or floating TX must not produce an extra
                // reference on B. Only an idle listener can release A.
                assert(!board.arm);
                time=std::max(time,lineRemoved);
            }
            time+=us;
            // In a group the host answers this barrier only when the
            // preceding receiver has released the event DMA engine.
            if (waitGrants) {--waitGrants;return;}
            if (problem==1) return;
            if (problem==2) return PXIeCancel(gates+1);
            if (problem==3) {gates[4].waiting^=1;return;}
            if (problem==4) {gates[1].waiting^=1;return;}
            if (problem==5) {gates[1].released=1;return;}
            if (problem==6) {gates[0].released=0;return;}
            assert(PXIeAnswer(gates+1,PXIeWaiting(gates)));
            return;
        }
        const bool late=window && cmd==2 && board.arm && us==(window==1 ? 1250u:2500u);
        if (late) {
            assert(!installed && !grantsIssued && !board.txWrites);
            board.time=time+=us;
        } else ListenerBus::delayUS(us);
        if (cmd==2 && (us==500 || late) && board.arm && PXIeWaiting(gates) && !PXIeReleased(gates)) {
            if (problem==7) return PXIeCancel(gates);
            if (problem==8) {gates[0].released=1;return;}
            if (problem==9) {++gates[0].waiting;return;}
            if (problem==10 || time<stopAt) return;
            assert(PXIeAnswer(gates,PXIeWaiting(gates)));
        }
    }
    void MemoryWrite32(unsigned bar,unsigned regID,uint32_t value) {
        assert(regID!=trig::tx && regID!=0x20a30 && regID!=0x20a34);
        if (regID==0x26810) {
            assert(!grantsIssued && board.received==board.expectedSlots && time>=stopAt && PXIeWaiting(gates+4)==1+board.expectedSlots &&
                   PXIeReleased(gates+1)==PXIeWaiting(gates));
            ++grantsIssued;
            if (window || board.expectedSlots>=4) {
                assert(cmd==6 && confirmations==2 && board.arm && board.latched && board.received==board.expectedSlots &&
                    !board.txWrites && !reg(regID) && enabled && value==40*board.expectedSlots+8 && ++grants==1 && EventsBus::prepared==3 && !completed);
                pairedReferences(data[0],45000000,board.epoch,board.incoming,false,board.expectedPre,board.expectedPost,board.expectedSlots);
                reg(regID)=8*(board.expectedSlots+1);
                reg(0x22a0)=32*board.expectedSlots;
                return;
            }
        }
        if (prepared && regID==0x20184 && value==1) enter=gates[2];
        if (prepared) ListenerBus::MemoryWrite32(bar,regID,value);
        else ReceiverBus::MemoryWrite32(bar,regID,value);
    }
    void MemoryRead32(unsigned bar,unsigned regID,uint32_t *v) {
        ListenerBus::MemoryRead32(bar,regID,v);
        if (regID==0x201f8 && *v!=UINT32_MAX) {
            if (serial.selectors==3) *v&=~serial.loadMask;
            if (++statusReads==badRead) *v^=xorBits;
        }
        // The B card in the v175 stop had state 6 and zero records
        // at the latch. Model two distinct ways to fail the STOP check.
        if (problem>=18 && PXIeReleased(gates) && !PXIeWaiting(gates+4)) {
            if (regID==0x201a0 && board.arm && *v==5 && !board.received) *v=6;
            if (!board.arm && regID==0x210a4 && problem==18) ++*v;
            if (!board.arm && regID==0x201f8 && problem==19) *v|=0x100;
        }
        if (window && regID==0x2109c && board.armed && board.received<board.expectedSlots && time-board.epoch>=90000)
            *v=window==1 ? 1000000000:2000000000;
        if (!board.arm) return;
        if (problem==11 && regID==0x2109c && !PXIeWaiting(gates)) *v=8;
        if (problem==12 && regID==0x201a0 && !PXIeWaiting(gates)) *v=6;
        if (problem==13 && regID==0x201a0 && time>board.epoch+3000) *v=32;
        if (problem==14 && regID==0x201f8 && PXIeReleased(gates)) *v|=256;
        if (problem==15 && regID==0x210a4 && PXIeReleased(gates)) *v=board.expectedSlots+1;
    }
};
