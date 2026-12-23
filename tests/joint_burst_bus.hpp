#pragma once
#include "burst_bus.hpp"
#include "../Driver/Tomic/TomicJointBurst.hpp"

namespace quad=topaz::analog::jointBurst;
namespace bx=topaz::cross;
constexpr uint64_t clocks(uint64_t us) {return us*625/4;}
template<unsigned N> static void quadEvents(uint8_t *dst,uint64_t epoch,uint64_t armed,const uint64_t (&edge)[N],bool tdc,bool mixed=false) {
    uint64_t start=clocks(armed)+epoch;
    unsigned k=0;
    auto put=[&](unsigned tag,uint64_t v){pxie::putLE64(dst+8*k++,(uint64_t(tag)<<61)|v);};
    for (auto instant:edge) {
        const uint64_t ref=clocks(instant)+epoch;
        assert(ref>=start+160000);
        const unsigned slot=k/(tdc ? 5:4);
        const bool early=tdc && mixed && slot>0;
        put(2,start);
        if (early) put(5,((ref-19)<<12)|0x076);
        if (early && slot==1) { put(7,ref);put(3,ref); }
        else { put(3,ref);put(7,ref); }
        if (tdc && !early) put(5,((ref-19)<<12)|0x076);
        put(4,ref-start+170003);
        start=ref+170283;
    }
}

template<unsigned N> struct TrainSender:StepsBus<N> {
    using ComparatorBus=StepsBus<N>;
    using ComparatorBus::cmd,ComparatorBus::grants,ComparatorBus::time,ComparatorBus::board;
    using ComparatorBus::installed,ComparatorBus::startedOnce,ComparatorBus::fault,ComparatorBus::data;
    using ComparatorBus::mixedTriplets;
    PXIeBarrier gates[6]{};
    PXIeBarrier &ready=gates[0],&retired=gates[1];
    uint64_t began=0,edge[N]{},enabledAt=0,offAt=0;
    unsigned mode=0,tx=0,rx=0,polls[2]{};
    bool rechecked=false,gateTest=false;
    unsigned gateWrites=0,gateFault=0,gatePin=0,gateStarts=0,gateStops=0,liveReads=0;
    bool echoPFI=false;
    uint64_t onAt=0;
    explicit TrainSender(bool second=false):ComparatorBus(second) {}
    void delayUS(unsigned us) {
        if (gateTest && us==PXIePulseSettleUS) {
            assert(cmd==2 && tx==1 && gateStarts==gateStops+1 && !installed && !grants);
            time+=gateFault==25 ? 12000:us;
            return;
        }
        if (cmd!=2 || us!=200 || !(PXIeWaiting(&ready) || PXIeWaiting(&retired)))
            return ComparatorBus::delayUS(us);
        bool second=PXIeWaiting(&retired)!=0;
        auto &p=second ? retired:ready;
        assert(!installed && !startedOnce && !grants && !board.reg(trig::tx));
        time+=us;
        if (++polls[second]!=(second ? (N>4 ? 96u:28u):42u)) return;
        if (mode==(second ? 4u:1u)) return;
        if (mode==(second ? 5u:2u)) {PXIeCancel(&p);return;}
        if (mode==(second ? 6u:3u)) {p.released=PXIeWaiting(&p)+1;return;}
        if (mode==(second ? 15u:14u)) gates[5].waiting^=1;
        assert(PXIeAnswer(&p,PXIeWaiting(&p)));
    }
    void ConfigurationWrite16(unsigned a,uint16_t v) {
        if (v==6) {
            assert(!gatePin && gateStarts==gateStops && gateWrites==(gateTest ? 20u:0u));
            assert(tx==3 && rx==2 && !board.reg(trig::tx) && rechecked &&
                PXIeWaiting(&retired) && PXIeReleased(&retired)==PXIeWaiting(&retired));
        }
        ComparatorBus::ConfigurationWrite16(a,v);
    }
    void MemoryWrite32(unsigned bar,unsigned a,uint32_t v) {
        if (a==0x20a34 || a==0x20e20) {
            assert(gateTest && cmd==2 && !installed && !grants && !startedOnce && board.arm && tx==1);
            if (a==0x20a34) {
                assert((v==0x130 && !gatePin) || (v==0x30 && gatePin==0x130) || (!v && gatePin==0x30));
                assert(gateStarts==gateStops);
                gatePin=v;
            } else {
                assert(gatePin==0x130);
                if (v==2) {
                    assert(gateStarts==gateStops && board.records==gateStarts);
                    ++gateStarts;
                    onAt=time;
                } else {
                    assert(v==1 && gateStarts==gateStops+1);
                    assert(gateFault || (time>=onAt+34000 && time<onAt+60000));
                    ++gateStops;
                }
            }
            ++gateWrites;
            return;
        }
        if (a==trig::rx && (v==analog::coupled::routedRX || (rx==1 && v==analog::analogRx))) {
            assert(cmd==2 && !installed && !board.reg(trig::tx));
            if (!rx) assert(!tx && !board.arm && board.reg(a)==analog::analogRx);
            else assert(!tx || tx==3);
            ++rx;
            board.reg(a)=v;
            return;
        }
        if (a==trig::tx) {
            assert(cmd==2 && !installed && tx<3 && rx==1 && board.arm);
            assert(v==(tx==0 ? bx::enabled:tx==1 ? bx::disabled:0u));
            if (tx==0) {
                assert(rechecked && !board.records && board.steps==1 && board.reg(trig::rx)==analog::coupled::routedRX);
                assert(PXIeWaiting(&ready) && PXIeWaiting(&ready)==PXIeReleased(&ready));
                enabledAt=time;
            }
            if (tx==2) offAt=time;
            ++tx;
            board.reg(a)=v;
            return;
        }
        unsigned prior=board.records;
        ComparatorBus::MemoryWrite32(bar,a,v);
        if (a==0x20184 && v==1) began=time;
        if (board.records>prior) {
            assert(tx==1 && !grants && !installed && prior<N);
            edge[prior]=time;
        }
        if (a==0x26810 && !fault) quadEvents(data[0],100000,began,edge,true,mixedTriplets);
    }
    void MemoryRead32(unsigned bar,unsigned a,uint32_t *v) {
        const bool ack=a==0x2109c && board.arm && PXIeReleased(&ready) && !tx;
        if (ack) EdgeBus::MemoryRead32(bar,a,v);
        else ComparatorBus::MemoryRead32(bar,a,v);
        if (*v==UINT32_MAX || board.gone) return;
        if (gateTest && tx==1) {
            if (a==0x20a34) {
                *v=echoPFI ? gatePin:0;
                if (gateFault==22 && !gateWrites) *v=0x110;
                if (gateFault==23 && gateWrites==1) *v=0x133;
                if (gateFault==24 && gateWrites==2) *v=0x133;
                if (gateFault==26 && gateWrites==2 && ++liveReads==2) *v=0x133;
                if (gateFault==27 && gateWrites==5) *v=0x30;
                if (gateFault==28 && gateWrites==17) *v=echoPFI ? 0:0x130;
            }
            if (gateFault==29 && a==0x201f8 && gateWrites==7) *v=0xc02;
        }
        if (a==trig::tx && tx==1 && mode==7) *v=1;
        if (a==trig::tx && tx==3 && mode==8) *v=1;
        if (a==trig::tx && tx==1 && mode==9 && board.records==2) *v=1;
        if (a==trig::tx && tx==1 && mode==10) *v=0;
        if (a==0x2109c && board.arm && board.records<N) {
            const uint64_t from=board.records ? clocks(edge[board.records-1])+170283:clocks(began);
            assert(began && clocks(time)>from);
            *v=uint32_t((clocks(time)-from)*64);
            if (ack) { rechecked=true; if (mode==11) *v=0; }
        }
        if (mode==12 && a==0x210a4 && rechecked && !tx) *v=1;
    }
};

#include "cross_event_bus.hpp"

using FourSender=TrainSender<4>;
template<unsigned N> struct TrainListener:CrossBus<false> {
    PXIeBarrier armed{},notice{quad::Profile<N>::value(),0};
    uint64_t edge[N]{},disabled=0,masterAt=0;
    unsigned issue=0;
    explicit TrainListener(const TrainSender<N> &d,unsigned fail=0):disabled(d.offAt),issue(fail) {
        scenario=6;
        board.expectedSlots=N;
        time=board.time=PXIeWaiting(&d.ready)+200;
        extent=topaz::dma::EventBatch<N>::extent;
        num=4*N;
        for (unsigned i=0;i<N;++i) edge[i]=board.incoming[i]=d.edge[i];
        if (issue>=1 && issue<=4)
            for (unsigned i=issue-1;i<N;++i) board.incoming[i]=UINT64_MAX;
        if (issue>=5 && issue<=8) scenario=issue+2;
        if (issue>=9 && issue<=11) scenario=issue-8;
        if (issue==18) armed.released=1;
        if (issue==22+N) notice.waiting^=1;
        if (issue>=22 && issue<22+N) board.incoming[issue-22]=UINT64_MAX;
    }
    void delayUS(unsigned us) {
        if (cmd==2 && us==quad::TrainReceiver<N>::intervalUS) {time+=us;return;}
        if (cmd==2 && us==200 && time<disabled) {
            assert(!grants && !installed && !startedOnce && PXIeWaiting(&page));
            time+=us;
            return;
        }
        CrossBus::delayUS(us);
    }
    void ConfigurationWrite16(unsigned a,uint16_t v) {
        if (v==6) {
            assert(!masterAt && disabled && time>=disabled && PXIeWaiting(&page) &&
                PXIeReleased(&page)==PXIeWaiting(&page) && !board.txWrites);
            masterAt=time;
        }
        CrossBus::ConfigurationWrite16(a,v);
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        CrossBus::MemoryRead32(b,a,v);
        if (*v==UINT32_MAX || board.gone) return;
        if (a==0x2109c && board.arm && board.received<N) {
            const uint64_t from=board.received ? clocks(edge[board.received-1])+170283:clocks(board.epoch);
            assert(clocks(time)>from);
            *v=uint32_t((clocks(time)-from)*64);
            if (issue==12 && board.received==2) *v=0;
            if (issue==13 && board.received==1) *v=2147483648u;
        }
        if (a==0x201a0 && issue==23+N && board.received==2) PXIeCancel(&notice);
        if (a==0x210a4 && issue==14 && board.received==1) *v=2;
        if (a==0x201a0 && issue==15 && board.received==2) armed.waiting++;
        if (a==0x201a0 && issue==16 && board.received==1) *v=10;
        if (a==0x201a0 && issue==17 && board.received==2) *v=31;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        if (a!=0x26810) {CrossBus::MemoryWrite32(b,a,v);return;}
        assert(cmd==6 && prepared==3 && board.arm && board.latched && board.received==N &&
               masterAt && confirmations==2 && !reg(a) && enabled && v==40*N+8 && ++grants==1);
        quadEvents(data[0],987654321,board.epoch,edge,false);
        if (issue==19) pxie::putLE64(data[0]+8*5,(5ull<<61)|456);
        if (issue==20) pxie::putLE64(data[0]+8*11,(4ull<<61)|42);
        unsigned n=4*N-unsigned(issue==21);
        reg(a)=v-n*8;
        reg(0x22a0)=n*8;
    }
};
using FourListener=TrainListener<4>;
