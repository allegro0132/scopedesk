#include "link_bus.hpp"
#include "../Driver/DMA/DMAStamp.hpp"
struct StampBus : LinkBus {
    unsigned impulse=0, pops=0, fired=0, streamStarts=0, ack=0;
    unsigned words=1, fault=0, prefix=0, routes=0;
    bool emptyFlag=false;
    bool edge=false, enabled=false, resetSeen=false, noEcho=false;
    StampBus() {
        wide=true; ioMasterGate=true; engineNumber=2; chan=0x2200;
        reg(0x20168)=Stamp::expect;
        reg(0x20184)=4;
        extent=64;
        reg(0x26818)=16;
    }
    void delayUS(unsigned us) { assert((us==1000 && cmd==2) || (us==500 && cmd==6)); time+=us; }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        LinkBus::MemoryRead32(b,a,v);
        if (a==0x20170) {
            assert((reg(0x20168)&2) && ++pops<=96);
            *v=pops;
            if (io==gone) *v=UINT32_MAX;
        }
        if (a==0x26904 && cmd==6 && fault==21) *v=0;
        if (a==0x26904 && routes==1 && !startedOnce && fault==22) *v=0;
        if (a==0x26904 && routes==2 && fault==23) *v=0x2000;
        if (a==0x22a0 && stoppedOnce && fault==11) *v=16;
        if (a==0xa4 && cmd==6 && (fault==17 || (fault==18 && impulse))) *v=modeLA;
        if (a==0x2260 && impulse && !stoppedOnce && fault==19) *v|=err;
        if (a==0x26810 && enabled && impulse && fault==20) *v=33;
    }
    void receive() {
        assert(cmd==6 && enabled && startedOnce && !stoppedOnce && prepared==3 && !completed);
        assert(reg(0x26810)==Stamp::limit-prefix);
        unsigned length=prefix+8*words;
        if (fault==1) return;
        if (fault==2) length=4;
        if (fault==3) length=48;
        reg(0x26810)=fault==4 ? 8 : Stamp::limit-length;
        reg(0x22a0)=length;
        if (fault==5) return;
        for (unsigned i=0; i<words; ++i) {
            uint64_t tag= (i==0 && fault!=6) || fault==7 ? 1 : 5;
            if (fault==24) tag=6;
            if (fault==25) tag=0;
            pxie::putLE64(data[0]+prefix+8*i,(tag<<61)|0x10203040506|i);
        }
        if (fault==8) data[0][length]^=1;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        if (a<0x20000) { LinkBus::MemoryWrite32(b,a,v); return; }
        assert(b==7 && (cmd&2));
        if (a==0x26904) {
            assert(cmd==2 && !enabled && (!startedOnce || stoppedOnce) && ++routes<=2);
            assert((routes==1 && v==0x2000) || (routes==2 && v==0));
        }
        if (++writes==lost) return;
        switch (a) {
        case 0x26904:
            reg(a)=v;
            break;
        case 0x20184: assert(cmd==2 && (v==4||!v)); reg(a)=v; break;
        case 0x2016c: assert(cmd==2 && (!v||v==topaz::fifo::config)); reg(a)=v;break;
        case 0x26818: assert(cmd==2 && (v==16||!v)); if (!noEcho) reg(a)=v;break;
        case 0x2024c:
            if (v==3) {
                assert(cmd==6 && reg(a)==2 && ++impulse==1 && (reg(0x20168)&3)==1);
                receive();
                if (edge) reg(0x20168)|=2;
            } else {
                assert(cmd==2 && (v==2 || !v)); reg(a)=v;
            }
            break;
        case 0x20168:
            if (v==2) {
                assert(enabled && cmd==6 && ++fired==1);
                if (fault!=12) reg(a)|=1;
            } else if (v==4) {
                assert((reg(a)&3)==1);
                if (fault!=13) reg(a)|=2;
            } else {
                assert(v==1 && pops==96 && ++ack==1);
                if (fault!=14) reg(a)=Stamp::expect;
            }
            break;
        case 0x26810:
            assert(cmd==6 && v==Stamp::limit && reg(0x26800)==0x101 && !reg(a) && enabled);
            reg(a)=v;
            if (prefix) {
                reg(a)-=prefix;
                reg(0x22a0)=fault==16?0:prefix;
                pxie::putLE64(data[0],0x2000000001000002);
            }
            if (fault==15) { reg(a)=16; reg(0x22a0)=16; }
            break;
        case 0x26800:
            assert(cmd==6 || cmd==2);
            switch (v) {
            case 0: break;
            case 1: reg(a)=0x401;break;
            case 2: reg(a)=(reg(a)&~3)|2;break;
            case 4: reg(0x26810)=0; break;
            case 0x100:
                assert(reg(0x26904)==0x2000 && cmd==6 && ++streamStarts==1 && reg(a)==0x401 && !reg(0x26810));
                enabled=true; reg(a)=0x101;
                if (fault==9) reg(a)|=0x4000;

                break;
            case 0x200:
                resetSeen=true;
                if (cmd==2 || fault!=10) {
                    reg(a)=emptyFlag && cmd==6 ? 0x40401 : 0x401;enabled=false;
                }
                break;
            default:assert(false);
            }
            break;
        default: assert(false);
        }
    }
    Stamp run() {
        Stamp stamp;
        Test test(this,7,*this,*this,stamp.bus,&stamp);
        assert(stamp.begin() && !stamp.begin());
        test.run(true);
        auto &r=stamp.bus;
        assert(r.finished && r.writes==writes && r.reads==io);
        const unsigned steps=writes+io+cfg+n;
        test.run(true);
        assert(writes+io+cfg+n==steps && !stamp.begin());
        assert(prepared==completed || (r.flags&retained));
        assert(!enabled || (r.flags&retained));
        assert(!startedOnce || stoppedOnce);
        assert(!streamStarts || resetSeen || (r.flags&retained) || !enabled);
        if (stamp.ok()) {
            assert(!cmd && reg(0x26800)==(emptyFlag?0x40402u:0x402u) && reg(0x26810)==0 && reg(0x26818)==(noEcho?0u:16u));
            assert(reg(0x20184)==stamp.timingOld && reg(0x2024c)==stamp.eventOld && reg(0x20168)==Stamp::expect && !reg(0x2016c));
            assert(impulse==1 && pops==96 && ack==1 && completed==3 && resetSeen);
            assert(r.count==prefix+8*words && stamp.words[prefix/8]==0x2000010203040506ull);
            assert(!r.ok());
        }
        uint64_t v[16];
        stamp.details(v);
        assert((v[PXIeStampStatus]>>32)==stamp.ok());
        stamp.trace(v);
        if (stamp.ok()) {
            assert(v[8]>0 && v[9]>=v[8] && v[9]-v[8]<50000 && !v[10]);
            assert(v[0]==stamp.words[4] && (v[1]>>32)==0x401 && uint32_t(v[2])==0);
            assert(uint32_t(v[3])==stamp.left && (v[3]>>32)==stamp.left);
            assert(v[4]==pair(ioMaster,ioMaster));
            assert(routes==(stamp.route.old==0 ? 2u : 0u) && reg(0x26904)==stamp.route.old);
            assert(v[6]==pair(stamp.route.old,0x2000) && v[7]==pair(0x2000,stamp.route.old));
        }
        return stamp;
    }
};
int main() {
    unsigned trials=0;
    for (bool edge : {true,false}) {
        StampBus t;
        t.edge=edge;
        auto s=t.run();
        if (!s.ok()) fprintf(stderr,"fault %d field %x=%x flags %x,%x phase %d reads %u, count %llu, obs %u, left %x\n",int(s.bus.fault),s.bus.errorAt,s.bus.errorValue,s.bus.flags,s.flags,int(s.bus.failedAt),s.bus.reads,s.bus.count,s.observed,s.left);
        assert(s.ok() && s.flags==(edge?30687:30719));
        printf("Timestamp %s: %u reads, %u writes, %u us\n",edge?"edge":"pulse",
                t.io,t.writes,s.bus.elapsed);
        for (unsigned i=1; i<=t.io; ++i) {
            StampBus f; f.edge=edge; f.gone=i;
            auto bad=f.run(); assert(!bad.ok()); ++trials;
        }
        for (unsigned i=1; i<=t.writes; ++i) {
            StampBus f; f.edge=edge; f.lost=i; (void)f.run(); ++trials;
        }
        for (unsigned i=1; i<=t.io; ++i) {
            StampBus f; f.edge=edge; f.offline=i; (void)f.run(); ++trials;
        }
    }
    for (unsigned i=1;i<=15;++i) {
        StampBus f; f.fault=i; f.words=i==7?2:1; auto s=f.run();
        assert(!s.ok() && s.bus.fault!=Fault::none);
        if (i==10) assert(s.bus.flags&retained);
        ++trials;
    }
    for (unsigned i : {17,18,19,20,21,22,23,24,25}) {
        StampBus f; f.fault=i; auto s=f.run();
        assert(!s.ok() && s.bus.fault!=Fault::none && !f.cmd && !f.enabled);
        ++trials;
    }
    {
        StampBus f; f.words=5; auto s=f.run();
        assert(!s.ok() && s.words[4] && s.left==0 && s.changed==5 && s.bus.fault==Fault::payload);
        ++trials;
    }
    for (unsigned i=1;i<=4;++i) {
        StampBus f; f.words=i; auto stamp=f.run();
        assert(stamp.ok()==(i<=2) && bool(stamp.flags&Stamp::tdc)==(i==2)); ++trials;
        StampBus g; g.badCfg=i; assert(!g.run().ok()); ++trials;
    }
    for (unsigned i=1; i<=9; ++i) {
        StampBus f; f.fail=i; assert(!f.run().ok()); ++trials;
    }
    for (unsigned i=1;i<=3;++i) {
        StampBus f; f.corrupt=i; assert(!f.run().ok()); ++trials;
    }
    {
        StampBus f; f.reg(0x26904)=0x2000;
        auto s=f.run(); assert(s.ok() && !f.routes && s.bus.writes==82); ++trials;
    }
    for (auto a:{0x26904,0x20184,0x2024c,0x20168,0x2016c,0x26818}) {
        StampBus f; f.reg(a)=0x10001; assert(!f.run().ok() && !f.startedOnce); ++trials;
    }
    {
        StampBus z;
        z.noEcho=true; z.reg(0x26818)=0; z.reg(0x20184)=0; z.reg(0x2024c)=2;
        auto s=z.run(); assert(s.ok() && !s.sizeRead && s.bus.writes==82); ++trials;
    }
    {
        // v24A. An early word may not satisfy the new-event requirement.
        Stamp s;
        uint8_t real[16]{};
        s.prefix=8; s.observed=16; s.left=24; s.flags=Stamp::pulsed;
        pxie::putLE64(real,0x200000003adab745ull);
        pxie::putLE64(real+8,0x20000006cf391d6bull);
        assert(s.validate(real,16) && (s.flags&Stamp::path) && !(s.flags&Stamp::tdc));
        for (uint64_t bad : {0x200000003adab745ull,0x2000000000000001ull,0xa0000006cf391d6bull}) {
            Stamp stale;
            stale.prefix=8; stale.observed=16; stale.left=24; stale.flags=Stamp::pulsed;
            pxie::putLE64(real+8,bad);
            assert(!stale.validate(real,16));
            ++trials;
        }
    }
    for (unsigned k : {0,1,16}) {
        StampBus f;
        f.emptyFlag=true; f.prefix=8; f.fault=k;
        auto s=f.run();
        assert(s.ok()==(k!=1) && s.prefix==8 && s.committed==(k==16?0u:8u));
        assert(s.bus.completed==3 && !s.bus.code && s.streamEnd==0x40402);
        ++trials;
    }
    printf("Timestamp: %u scenarios, bounded to 40 B\n",trials);
}
