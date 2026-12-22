#include "../Driver/DMA/DMARecovery.hpp"
#include <cassert>
#include <cstdio>
#include <vector>
using namespace topaz::dma;
struct Bus {
    std::vector<unsigned> regs=std::vector<unsigned>(0x3000/4);
    uint16_t cmd=0;
    unsigned reads=0,writes=0,drop=0,lost=0,commands=0,bad=0;
    uint32_t &reg(unsigned a) { assert(a<0x3000 && !(a&3)); return regs[a/4]; }
    Bus() {
        reg(0)=0xc0107ad0;reg(0x10ac)=0x76d01093;reg(0xc)=0x50489030;
        reg(0x10)=0x02090004;reg(0x1c)=0x2000;reg(0x448)=1;
        reg(0xa4)=link::modeLA;reg(0x2260)=0x1000c002;
        for (unsigned i=0;i<16;++i) {
            reg(0x2058+256*i)=reg(0x2054+256*i)=2;
        }
        reg(0x2248)=0x34220000; reg(0x2250)=48;
    }
    void ConfigurationRead16(unsigned a,uint16_t *v) {assert(a==4);*v=cmd;}
    void ConfigurationWrite16(unsigned a,uint16_t v) {
        assert(a==4 && v==(commands==0 ? 2 : 0));
        if (++commands!=bad) cmd=v;
    }
    void MemoryRead32(unsigned b,unsigned a,unsigned *v) {
        assert(b==7 && cmd==2);*v=++reads==lost?0xffffffff:reg(a);
    }
    void MemoryWrite64(unsigned b,unsigned a,uint64_t v) {
        assert(b==7 && cmd==2 && a==0x2248 && v==0 && !writes);
        if (++writes!=drop) reg(a)=reg(a+4)=0;
    }
    void MemoryWrite32(unsigned b,unsigned a,unsigned v) {
        assert(b==7 && cmd==2);
        assert((a==0x2250 && !v && writes==1) ||
            (a==0xa4 && v==link::originalMode && !reg(0x2248) && !reg(0x2250) && writes==2));
        if (++writes!=drop) reg(a)=v;
    }
    bool run(bool valid=true) {
        Recovery r;
        r.run(this,7,valid);
        auto steps=commands+reads+writes;
        r.run(this,7,valid);
        assert(steps==commands+reads+writes && r.attempted && r.finished);
        assert(!cmd || !r.restored);
        uint64_t v[7]; r.meta(v);
        assert((v[0]>>32)==r.ok() && uint32_t(v[5]>>32)!=0x34220000);
        return r.ok();
    }
};
int main() {
    Bus a; assert(a.run() && a.writes==3 && !a.cmd);
    Bus b; b.reg(0x2248)=b.reg(0x2250)=0; b.reg(0xa4)=link::originalMode;
    assert(b.run() && !b.writes && b.reads==80);
    Bus stale; stale.reg(0xa4)=link::originalMode;
    assert(stale.run() && stale.writes==2 && stale.reads==83 && !stale.cmd &&
           !stale.reg(0x2248) && !stale.reg(0x2250) && stale.reg(0xa4)==link::originalMode);
    for (unsigned n=1;n<=stale.reads;++n) {
        Bus t; t.reg(0xa4)=link::originalMode;t.lost=n;assert(!t.run());
    }
    for (unsigned n=1;n<=2;++n) {
        Bus t; t.reg(0xa4)=link::originalMode;t.drop=n;assert(!t.run());
    }
    for (unsigned n : {0u,32u,48u}) {
        for (unsigned addr : {0u,0x12340000u}) {
            Bus t; t.reg(0xa4)=link::originalMode;
            t.reg(0x2248)=addr|7;t.reg(0x2250)=n|7;
            assert(t.run() && t.writes==((addr||n)?2u:0u));
        }
    }
    for (auto x : {0x2248,0x224c,0x2250,0x2260}) {
        Bus t; t.reg(0xa4)=link::originalMode;t.reg(x)=x==0x2260?2:0x1010;
        assert(!t.run() && !t.writes);
    }
    Bus c; assert(!c.run(false) && !c.commands);
    for (unsigned n=1;n<=a.reads;++n) { Bus t; t.lost=n; assert(!t.run()); }
    for (unsigned n=1;n<=3;++n) { Bus t; t.drop=n; assert(!t.run()); }
    for (unsigned n=1;n<=2;++n) { Bus t; t.bad=n; assert(!t.run()); }
    for (auto x : {0xa4,0x448,0x2058,0x2f54,0x2260,0x224c,0x2250,0x2248}) {
        Bus t; t.reg(x)=0x1001; assert(!t.run() && !t.writes);
    }
    Bus t; t.cmd=6; assert(!t.run() && !t.commands);
    printf("A recovery: wide %u/%u, default stale %u/%u, clean %u/%u reads/writes, BME always off\n",
           a.reads,a.writes,stale.reads,stale.writes,b.reads,b.writes);
}
