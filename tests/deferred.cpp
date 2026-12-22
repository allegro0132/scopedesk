#include "record_bus.hpp"
#include "events_bus.hpp"
#include "../Driver/DMA/TimedRecord.hpp"

// Test views share the command state and monotonic clock. A DMA descriptor
// requires two matching hardware counts. STOP must follow link cleanup.
struct Drain: EventsBus {
    bool armSent=false,confirmed=false,stopped=false,installEarly=false,recordComplete=false;
    unsigned variant=0,settled=0;
    Drain() {
        queuedWithoutCredit=true;
        num=PXIeEventWordCount;
        reg(0x20184)=0;
    }
    void delayUS(unsigned n) {
        if (cmd==2) { assert(n==500); time+=n; return; }
        EventsBus::delayUS(n);
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        EventsBus::MemoryRead32(b,a,v);
        if (*v==UINT32_MAX) return;
        if (cmd==2 && !startedOnce && a==0x22a0) {
            *v=variant==1 ? 0 : 40;
            if (variant==2) *v=48;
            if (variant==3 && ++settled>=2) *v=8;
            if (variant==4 && armSent) *v=0;
        }
        if (cmd==2 && armSent && !startedOnce && variant==5 && a==0x26810) *v=8;
        if (!enabled) return;
        if (variant==6 && a==0x26800) *v=0x40401;
        if (variant==7 && a==0x26810 && !armSent) *v=8;
        if (variant==8 && a==0x26810 && installed) *v=8;
        if (variant==9 && a==0x26810 && cmd==6 && !startedOnce) *v=8;
        if (variant==10 && a==0x26810 && startedOnce) *v=8;
        if (variant==11 && a==0xa4 && !armSent) *v=ioMaster;
        if (variant==12 && a==0x26800 && armSent) *v|=0x4008;
    }
    void MemoryWrite64(unsigned b,unsigned a,uint64_t v) {
        if (v) { assert(confirmed && !stopped); if (!confirmed || stopped) installEarly=true; }
        EventsBus::MemoryWrite64(b,a,v);
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        if (a==0x21098) {
            assert(v==1 && armSent && recordComplete && !stopped && !confirmed && !installed &&
                   !grants && !startedOnce && cmd==2);
            confirmed=true; ++writes;
            reg(0x2109c)=variant==13 ? 64 : 0;
            reg(0x210a4)=variant==14 ? 1 : 2;
            reg(0x201f8)=variant==15 ? 0xd03 : 0xc03;
            return;
        }
        if (a==0x26810) assert(confirmed && !stopped && armSent && startedOnce);
        if (a==0x26800 && v==0x100) assert(!stopped && !armSent && !grants && cmd==2);
        if (a==0x2258 && v==5) assert(confirmed && !stopped && armSent && enabled && !grants);
        EventsBus::MemoryWrite32(b,a,v);
        if (a==0x26810 && !fault) {
            // v61 A: the two real stop counts and the 578 tick interval.
            constexpr uint64_t values[]={5534703596,5534703755,5534703755,22670146597777,298,
                                         5534704174,5534704333,5534704333,22670148956074,298};
            constexpr unsigned tags[]={2,3,7,5,4};
            for (unsigned i=0;i<10;++i)
                pxie::putLE64(data[0]+i*8,(uint64_t(tags[i%5])<<61)|values[i]);
        }
    }
};
struct Board: RecordBus {
    Drain &d;
    explicit Board(Drain &dma):d(dma) {
        injected=20; cmd=2; reg(0x2024c)=2;reg(0x201f8)=0xc03;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(d.cmd==2);
        if (a==0x20184 && v==1) {
            assert(!d.armSent && d.enabled && !d.reg(0x26810) && !d.startedOnce && !d.installed && !d.grants && d.reg(0x26904)==8192);
            d.armSent=true;
        }
        if (armed && a==0x20184 && v==0x24) {
            assert(!d.startedOnce || d.stoppedOnce);
            d.stopped=true;
        }
        RecordBus::MemoryWrite32(b,a,v);
        if (armed && arm && a==0x21098 && v==1) {
            assert(latched && reg(0x201a0)==10 && !d.grants);
            d.recordComplete=true;
        }
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        assert(d.cmd==2);
        RecordBus::MemoryRead32(b,a,v);
        if (a==0x26800 && *v!=UINT32_MAX) *v=d.reg(a);
    }
};

unsigned trials=0, dmaReads=0, boardReads=0;
bool go(unsigned variant=0,unsigned gone=0,unsigned boardLoss=0,unsigned dmaFault=0) {
    ++trials;
    Drain d;
    Board c(d);
    d.variant=variant;d.fault=dmaFault;
    d.gone=gone;c.gone=boardLoss;
    rec::Result r;
    rec::TimedRecord<Board,Drain> f(&c,7,d,r,&c.available);
    f.deferred=true;
    assert(r.begin() && f.begin());
    Test test(&d,7,d,d,f.bus,&f);
    test.run(true);
    f.finishRecord();
    const auto count=d.io+d.writes+c.io+c.writes;
    test.run(true); f.finishRecord();
    assert(count==d.io+d.writes+c.io+c.writes && c.armed<=1 && d.grants<=1 && !d.installEarly);
    if (variant>=2) assert((variant==10 || !d.startedOnce) && !d.grants);
    if (variant==2 || variant==3 || variant==6 || variant==7 || variant==11) assert(!c.armed);
    const bool ok=r.ok() && f.recordReady();
    if (ok) {
        assert(d.cmd==0 && d.armSent && d.stopped && d.confirmed && f.controllerHeld && f.statusAtCompletion==0xc03 && f.zeroCreditChecks==4 && d.completed==3 && d.starts==1 && d.grants==1 &&
               !c.arm && !c.testMode && f.preArmCount==(variant==1 ? 0 : 40) && !f.preArmCredit &&
               f.afterGrant==8 && f.flags==13959 && f.bus.reads>=222 && f.waveformReady(nullptr)==false);
        uint32_t seek[2]{};
        assert(f.waveformReady(seek) && seek[0]==1920 && seek[1]==1920);
        if (trials==1) {
            uint64_t link[16],details[16],trace[16],ctrl[16],route[16],progress[16];
            f.meta(link); f.details(details); f.trace(trace);
            r.meta(ctrl);r.trace(route);r.snapshot(progress);
            for (auto list:{link,details,trace,ctrl,route,progress})
                for (unsigned i=0;i<16;++i) printf("%llu%s",(unsigned long long)list[i],i==15?"\n":" ");
            f.zeroCreditChecks=3;assert(!f.recordReady());f.zeroCreditChecks=4;
            f.preArmCount=48;assert(!f.recordReady());
            f.preArmCount=0;f.preArmCredit=f.limit;assert(!f.recordReady());
        }
    }
    if (trials==1) {
        dmaReads=d.io; boardReads=c.io;
        printf("DMA %u/%u, capture %u/%u\n",d.io,d.writes,c.io,c.writes);
        if (!ok) fprintf(stderr,"fault=%u/%u phase=%u flags=%x/%x reads=%u writes=%u pre=%llu count=%u\n",
            unsigned(r.error),unsigned(f.bus.fault),unsigned(f.bus.phase),r.flags,f.flags,d.io,d.writes,
            (unsigned long long)f.preArmCount,f.changed);
    }
    return ok;
}
int main(){
    assert(go()); assert(go(1));
    for (unsigned i=2;i<=15;++i) assert(!go(i));
    for (unsigned i=1;i<=17;++i) {
        if (i==8 || i==14) continue;
        assert(!go(0,0,0,i));
    }
    for (unsigned i=1;i<=dmaReads;++i) assert(!go(0,i));
    for (unsigned i=1;i<=boardReads;++i) assert(!go(0,0,i));
    printf("Deferred: %u cases, stable completion, event DMA, master off before STOP\n",trials);
}

