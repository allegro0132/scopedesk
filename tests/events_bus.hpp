#pragma once
#include "link_bus.hpp"
#include "../Driver/DMA/DMAEvents.hpp"

struct EventsBus : LinkBus {
    unsigned grants=0,starts=0,reset=0,routes=0,waits=0,fault=0,num=2;
    bool noEcho=false,enabled=false,deferData=false;
    EventsBus() {
        wide=true; engineNumber=2; chan=0x2200; ioMasterGate=true; extent=RecordEvents::extent;
        reg(0x2024c)=2;
        for (unsigned i=0;i<16;++i) reg(0x2058+i*256)=2;
    }
    void receive(unsigned words) {
        assert(cmd==6 && enabled && prepared==3 && !completed && grants==1);
        static constexpr unsigned tags[11]={2,3,7,5,4,2,3,7,5,4,1};
        static constexpr unsigned coarse[11]={2,3,7,4,2,3,7,4,1,1,1};
        assert(words<=11);
        for (unsigned j=0;j<words;++j) {
            uint64_t tag=fault==17 ? 0 : PXIeEventHasTDC ? tags[j] : coarse[j];
            if (fault!=9) pxie::putLE64(data[0]+8*j,(tag<<61)|uint64_t((j%(4+PXIeEventHasTDC)==2 ? j-1 : j)+17));
        }
        reg(0x26810)=RecordEvents::limit-words*8;
        reg(0x22a0)=words*8;
    }
    void delayUS(unsigned us) {
        assert(cmd==6 && us==500 && ++waits<=(deferData?5u:3u));
        time+=us;
        if (waits==1 && fault==8) receive(2);
        if (fault==5) time+=35000;
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        LinkBus::MemoryRead32(b,a,v);
        if (io==gone) return;
        if (fault==4 && a==0x21030 && stoppedOnce) *v=0x13;
        if (fault==6 && a==0x2260 && enabled) *v|=err;
        if (fault==10 && a==0x26904 && cmd==6) *v=0;
        if (fault==11 && a==0x22a0 && waits && !stoppedOnce) *v=0;
        if (fault==12 && a==0x22a0 && stoppedOnce) *v^=8;
        if (fault==13 && a==0x26800 && stoppedOnce) *v=0x401;
        if (fault==14 && a==0x20184 && stoppedOnce) *v=1;
        if (fault==15 && a==0x2024c && stoppedOnce) *v=3;
        if (fault==16 && a==0x26810 && enabled && waits) *v=RecordEvents::limit;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        if (a<0x20000) { LinkBus::MemoryWrite32(b,a,v);return; }
        assert(b==7 && cmd&2);
        if (++writes==lost) return;
        switch (a) {
        case 0x26904:
            assert(cmd==2 && (v==0x2000 || !v) && ++routes<=2);
            reg(a)=v;break;
        case 0x26818:
            assert(cmd==2 && (v==16 || !v));
            if (!noEcho) reg(a)=v;
            break;
        case 0x26800:
            if (v==1) reg(a)=0x401;
            else if (v==0x200) {
                ++reset;
                if (fault!=7 || cmd==2) { reg(a)=cmd==6 ? 0x40401 : 0x401; enabled=false; }
            } else if (v==4) reg(0x26810)=0;
            else if (v==2) reg(a)=(reg(a)&~3)|2;
            else if (v==0x100) {
                assert(++starts==1 && (queuedWithoutCredit ? (cmd==2 && !startedOnce && !installed && reg(0xa4)==originalMode) : cmd==6) && !reg(0x26810) && reg(0x26904)==0x2000);
                enabled=true; reg(a)=0x40101;
            } else assert(!v);
            break;
        case 0x26810:
            assert(cmd==6 && !reg(a) && enabled && v==RecordEvents::limit && ++grants==1);
            reg(a)=v;
            if (!deferData && fault!=1) receive(fault==8 ? 1 : num);
            if (fault==2) reg(0x22a0)=RecordEvents::limit+8;
            if (fault==3) reg(0x26810)=31;
            break;
        default: assert(false); // Never touch pulse, event selection or analog controls.
        }
    }
    RecordEvents run() {
        RecordEvents e;
        assert(e.begin() && !e.begin());
        Test probe(this,7,*this,*this,e.bus,&e);
        probe.run(true);
        auto operations=writes+io;
        probe.run(true);
        auto &r=e.bus;
        assert(operations==writes+io && r.finished && r.reads==io && r.writes==writes);
        uint64_t v[16]{};
        e.meta(v); assert((v[PXIeLinkFlags]>>32)==e.ok());
        e.details(v); assert((v[0]>>32)==e.ok() && v[15]==pair(RecordEvents::limit,RecordEvents::extent));
        e.trace(v);
        for (unsigned i=0;i<PXIeEventCapacity;++i) assert(v[i]==(e.ok() && i<e.changed ? e.events[i] : 0));
        if (e.ok()) {
            assert(!cmd && !reg(0x26810) && e.changed==num && e.observed==8*num);
            assert(stoppedOnce && r.flags==0xeff && grants==1 && starts==1 && completed==3);
            assert(e.pairPresent()==(num>=4+PXIeEventHasTDC && fault!=17));
        }
        if (r.flags&retained) assert(!completed || fail);
        return e;
    }
};
