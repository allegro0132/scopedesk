#include "../Driver/DMA/StreamBlocks.hpp"
#include <cassert>
using namespace topaz::stream;
#include <cstdio>
#include <initializer_list>

struct BurstBus {
    uint64_t time=200000;
    unsigned pci=2, pin=0, reject=0, gone=0, fault=0, read=0, write=0, ticks=0;
    uint32_t online=1;
    bool echo=true, active=false;
    uint64_t nowUS() {return time;}
    void delayUS(unsigned us) {
        assert(active && pin==0x130 && us==2000);
        time+=fault==1 ? 0:fault==2 ? 100001:us;
        if (++ticks==6 && fault==3) online=0;
    }
    void ConfigurationRead16(unsigned a,uint16_t *v) {
        assert(online && a==4);
        *v=pci;
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        assert(online && pci==2 && b==7);
        switch (a) {
        case 0:*v=0xc0107ad0;break;
        case 0x448:*v=32;break;
        case 0x20000:*v=0x4f68696f;break;
        case 0x20010:*v=0x728;break;
        case 0x201f8:*v=0xc03;break;
        case 0x20a10:case 0x20a30:*v=0;break;
        case 0x20a34:*v=echo?pin:0;break;
        default:assert(false);
        }
        if (++read==gone) {*v=UINT32_MAX;online=0;}
        if (read==reject) *v^=1;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(online && pci==2 && b==7);
        if (a==ProbePulse::pin) {
            assert(!active);
            assert((!pin && v==0x130) || (pin==0x130 && v==0x30) || (pin==0x30 && v==0));
            pin=v;
        } else {
            assert(a==ProbePulse::counter && pin==0x130);
            assert(v==(active ? 1u:2u));
            active=v==2;
        }
        ++write;
    }
    bool tryOnce(ProbePulse &p,uint64_t epoch=100000) {
        topaz::record::Result r{};
        using IO=typename Front<BurstBus,BurstBus>::Control;
        IO io{this,7,*this,r,&online};
        const bool ok=p.run(io,epoch);
        assert(ok==p.ok() && !p.run(io,epoch));
        if (online) assert(!active && !pin);
        assert(write<=5);
        return ok;
    }
};
int main() {
    static_assert(PXIePFI1One<PXIeRingFour && PXIePFI1One>PXIeStreamFirst);
    for (unsigned n=1;n<=PXIeRingRounds;++n) {
        const uint64_t seq=(uint64_t(PXIePFI1Tag)<<32)|Journal::sequence(PXIeRingAfterFront,n);
        assert(ProbePulse::request(seq,n,PXIeRingAfterFront,10000));
        for (unsigned b=0;b<64;++b)
            assert(!ProbePulse::request(seq^(1ull<<b),n,PXIeRingAfterFront,10000));
        assert(!ProbePulse::request(seq,n-1,PXIeRingAfterFront,10000));
        assert(!ProbePulse::request(seq,n,0,10000));
        for (unsigned mv:{0u,1000u,5000u,20000u,0xc002710u})
            assert(!ProbePulse::request(seq,n,PXIeRingAfterFront,mv));
    }
    unsigned count=0;
    for (bool echo:{true,false}) {
        BurstBus b;
        b.echo=echo;
        ProbePulse p{};
        assert(b.tryOnce(p) && p.reads==148 && p.writes==5 && p.checks==36 && p.echo==(echo?0x130u:0u));
        unsigned fields=0;
        assert(p.publish(1,[&](const char *,uint32_t){++fields;return true;}) && fields==14);
        for (unsigned i=1;i<=p.reads;++i) {
            for (bool unplug:{false,true}) {
                ProbePulse x{};
                BurstBus bad;
                bad.echo=echo;
                if (unplug) bad.gone=i; else bad.reject=i;
                assert(!bad.tryOnce(x));
                if (i<=8) assert(!bad.write);
                if (i>8 && !unplug) assert(x.released && !bad.active && !bad.pin);
                ++count;
            }
        }
    }
    for (unsigned f:{1,2,3}) {
        ProbePulse p{};
        BurstBus b;
        b.fault=f;
        assert(!b.tryOnce(p));
        if (f!=3) assert(p.restored && p.stopped && p.released);
    }
    for (unsigned cmd:{0,4,6,65535}) {
        ProbePulse p{};
        BurstBus b;
        b.pci=cmd;
        assert(!b.tryOnce(p) && !b.write);
    }
    for (uint64_t epoch:{0u,60000u,102001u,200001u}) {
        ProbePulse p{};
        BurstBus b;
        assert(!b.tryOnce(p,epoch) && !b.write);
    }
    std::printf("PFI 1: %u read faults and removals, clock faults, 1024 token mutations, PCI gates passed\n",count);
}
