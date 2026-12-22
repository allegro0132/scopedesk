#include "link_bus.hpp"
struct Bus : LinkBus {
    Result run(bool valid=true) {
        Result r;
        r.wide=wide;
        Test test(this,7,*this,*this,r);
        test.run(valid);
        assert(!r.finished && r.begin() && !n && !writes);
        test.run(valid);
        assert(r.finished && !r.begin());
        auto step=n+io+cfg+writes;
        test.run(valid);
        assert(step==n+io+cfg+writes && r.reads==io && r.writes==writes);
        assert(!startedOnce || stoppedOnce);
        assert(!(r.flags&retained) || !r.ok());
        assert(prepared==completed || (r.flags&retained));
        uint64_t v[PXIeLinkScalars]{};
        r.meta(v);
        for (auto x : v) {
            assert(uint32_t(x)!=head && uint32_t(x>>32)!=head);
            assert(uint32_t(x)!=input && uint32_t(x)!=list);
            assert(uint32_t(x>>32)!=input && uint32_t(x>>32)!=list);
        }
        return r;
    }
};

int main() {
    unsigned trials=0, reads=0;
    for (unsigned i=0; i<2; ++i) {
        Bus t;
        t.preHigh=i;
        auto r=t.run();
        assert(r.ok() && r.evidence==15-i && r.writes==54 && !t.cmd);
        assert(t.config==std::vector<unsigned>({2,6,2,0}));
        assert(r.prepared==2 && r.completed==2 && !r.count && r.flags==0x2ff);
        assert(r.fetchPolls==1 && r.stopPolls==1 && r.elapsed>=r.masterUS);
        reads=r.reads;
        ++trials;
    }
    for (unsigned i=1;i<=reads;++i) {
        Bus t;
        t.gone=i;
        auto r=t.run();
        assert(!r.ok() && r.fault!=Fault::none && !t.cmd);
        ++trials;
    }
    for (unsigned i=1;i<=54;++i) {
        Bus t;
        t.lost=i;
        auto r=t.run();
        // A dropped redundant write can give the expected readback.
        // No grant is legal unless the active register set is correct.
        assert(!t.cmd);
        if (r.ok()) assert(!t.installed && t.completed==2 && r.count==0);
        ++trials;
    }
    for (unsigned i=53;i<=54;++i) {
        Bus t;
        t.lost=i;
        t.noReady=true; // The processor did not advance the address itself.
        auto r=t.run();
        assert(!r.ok() && !t.cmd && !t.completed && (r.flags&retained));
        ++trials;
    }
    for (unsigned i=1;i<=4;++i) {
        Bus t;
        t.badCfg=i;
        auto r=t.run();
        assert(!r.ok() && (i<3 || ((r.flags&retained) && !t.completed)));
        ++trials;
    }
    for (unsigned i=1;i<=6;++i) {
        Bus t;
        t.fail=i;
        auto r=t.run();
        assert(!r.ok() && r.code && (i<=4 ? t.config.empty() : (r.flags&retained)!=0));
        Bus v;
        v.invalid=i;
        assert(v.run().fault==Fault::layout && v.config.empty());
        trials+=2;
    }
    for (unsigned i=1;i<=2;++i) {
        Bus t;
        t.overlap=i;
        assert(t.run().fault==Fault::layout && t.config.empty());
        Bus d;
        d.direction=i;
        assert(d.run().fault==Fault::layout && d.config.empty());
        Bus b;
        b.corrupt=i;
        auto r=b.run();
        assert(r.fault==Fault::corrupt && !r.ok() && !(r.flags&intact));
        trials+=3;
    }
    for (unsigned i=1;i<=7;++i) {
        Bus t;
        t.mode=i;
        auto r=t.run();
        assert(!r.ok() && !t.cmd && t.stoppedOnce);
        if (i==5) assert((r.flags&retained) && !t.completed);
        if (i>5) assert(r.fault==Fault::count);
        ++trials;
    }
    for (unsigned i=1;i<reads;i+=4) {
        Bus t;
        t.stampBad=i;
        auto r=t.run();
        assert(!r.ok() && r.fault!=Fault::none && !t.cmd);
        ++trials;
    }
    for (unsigned i=0;i<8;++i) {
        Bus t;
        if (i==0) t.hung=true;
        if (i==1) t.stale=true;
        if (i==2) t.noReady=true;
        if (i==3) t.offline=60;
        if (i==4) t.offline=87;
        if (i==5) t.live=false;
        if (i==6) t.cmd=6;
        auto r=t.run(i!=7);
        assert(!r.ok());
        if (!i) assert((r.flags&retained) && !t.completed && !t.cmd && t.writes==52 && t.reg(0x2158)==1);
        if (i==1||i==2) assert(r.fault==Fault::timeout && !t.cmd && r.completed==2);
        if (i>=5) assert(t.config.empty() && !t.prepared && !t.writes);
        ++trials;
    }
    unsigned wideReads=0;
    for (unsigned i=0;i<8;++i) {
        Bus t;
        t.wide=true;
        t.skipReady=i&1;
        t.noMA=i&2;
        t.noNext=i&4;
        auto r=t.run();
        if (i==7) {
            assert(!r.ok() && r.fault==Fault::timeout && r.completed==3 && !t.cmd);
        } else {
            assert(r.ok() && r.flags==0xeff && r.writes==57 && r.completed==3 && r.reads==149);
            assert(t.reg(0xa4)==originalMode && !t.cmd);
            assert(bool(r.evidence&linkReady)==!t.skipReady);
            assert(bool(r.evidence&target)==!t.noMA);
            assert(bool(r.evidence&successor)==!t.noNext);
            wideReads=r.reads;
        }
        ++trials;
    }
    for (unsigned i=1;i<=wideReads;++i) {
        Bus t;
        t.wide=true;
        t.gone=i;
        auto r=t.run();
        assert(!r.ok() && r.fault!=Fault::none && !t.cmd);
        ++trials;
    }
    for (unsigned i=1;i<=57;++i) {
        Bus t;
        t.wide=true;
        t.lost=i;
        auto r=t.run();
        if (i==49 || i==50 || i==57) assert(!r.ok() && (i==57 || !t.startedOnce));
        if (r.ok()) assert(!t.installed && t.completed==3 && t.reg(0xa4)==originalMode);
        assert(!t.cmd);
        ++trials;
    }
    for (unsigned i=1;i<=9;++i) {
        Bus t;
        t.wide=true;
        t.fail=i;
        auto r=t.run();
        assert(!r.ok() && r.code && (i<=6 ? t.config.empty() : (r.flags&retained)!=0));
        ++trials;
    }
    for (unsigned i=1;i<=3;++i) {
        Bus t;
        t.wide=true;
        t.overlap=i;
        assert(t.run().fault==Fault::layout && t.config.empty());
        ++trials;
    }
    Bus h;
    h.wide=h.hung=true;
    auto r=h.run();
    assert(!r.ok() && (r.flags&retained) && !(r.flags&reverted) && !h.completed && !h.cmd);
    Bus s;
    s.wide=s.stale=true;
    r=s.run();
    assert(!r.ok() && r.fault==Fault::timeout && (r.evidence&unchanged) && (r.flags&reverted));
    trials+=2;
    std::printf("Dual-link: %u nominal reads, 57 writes, three pages\n",wideReads);
    std::printf("DMA link: %u trials, %u nominal reads, 54 writes, streams off\n",trials,reads);
}
