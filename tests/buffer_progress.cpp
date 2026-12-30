#define PXIE_TEST_BULK 1
#include "wave_bus.hpp"
#include <memory>

// Keep the original full TTC and credit checks after the short burst.
// A decreasing byte counter, including across the burst boundary, must
// never publish a page. Wall time alone must not create an interval.
struct CounterBus:WaveBus {
    unsigned scenario=0,step=0;
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        WaveBus::MemoryRead32(b,a,v);
        if (!issues || stoppedOnce || a!=0x21a0) return;
        ++step;
        if (scenario==1 && step<=6) *v=1536*step;
        if (scenario==2 && step<=5) *v=128;
        if (scenario==3 && step<=2) *v=step==1 ? 256:128;
        if (scenario==4 && step==4) *v=payloadBytes+128;
        if (scenario==4 && step<4) *v=0;
        if (scenario==5 && step==2) *v=payloadBytes-128;
        if (scenario==6 && step<=13) *v=step==13 ? 256:512;
        if (scenario==7 && step==1) *v=UINT32_MAX;
        if (scenario==8 && step==1) time+=31000;
        if (scenario==9 && step<9) *v=0;
    }
};
template<unsigned Slots>
static void stoppedSeek() {
    using Deep=WaveTransfer<true,true,false,false,Slots>;
    for (unsigned mode=0;mode<7;++mode) {
        auto storage=std::make_unique<WaveBus>();
        auto &d=*storage;
        Deep w;
        d.slot=w.slot=Slots-1;
        d.stride=w.slotSpan;
        d.seek=w.seek=0x40000;
        d.initial=d.payloadBytes=w.limit;
        d.reg(0x24800)=0x402;
        w.resuming=true;
        w.traceBuffer=mode!=2;
        d.seekStatus=0x13;
        if (!mode) d.fault=23; // 0x53 on the first read
        if (mode==1 || mode==2) d.confirmStatus=0x53;
        if (mode==3) d.seekStatus=0x53;
        if (mode==4) d.confirmStatus=0x1b;
        if (mode==5) d.fault=24;
        if (mode==6) d.endStatus=0x53;
        assert(w.begin());
        Test rx(&d,7,d,d,w.bus,&w);
        rx.run(true);
        assert(!d.cmd && d.seeks==3 && !w.seekReady(0x53));
        assert(w.ok()==(mode<2));
        if (mode<2) {
            assert(w.deferred53 && w.seekPolls==2 && w.firstSeek==0x13 && w.controller==0x13);
            assert(w.discardedSeek==(mode ? 0x13u:0u));
            assert(d.grants==1 && d.starts==1 && d.issues==1);
            w.traceBuffer=false;
            assert(!w.ok());
        } else if (mode!=6) assert(!d.grants && !d.issues && !d.starts);
    }
    WaveTransfer<false,true,false,true,Slots> witness;
    witness.resuming=witness.traceBuffer=true;
    assert(!witness.bufferSeek());
}

template<class Read>
static void exerciseCounter(CounterBus &d, Read &w) {
    const auto mode=d.scenario;
    Test io(&d,7,d,d,w.bus,&w);
    io.run(true);
    const bool good=mode<=2 || mode==9;
    assert(w.ok()==good && !d.cmd && d.grants==1 && d.issues==1);
    if (!good) return;
    const auto &v=w.progress;
    assert(v.issuedUS && v.issuedUS<v.doneUS && v.doneUS-v.issuedUS<=w.bus.masterUS);
    if (mode==1) {
        assert(v.firstBytes==1536 && v.lastBytes==9216 && v.lastUS>v.firstUS);
    } else {
        assert(v.firstUS==v.lastUS && v.firstBytes==v.lastBytes);
        assert(v.firstBytes==(mode==2 ? 128:0));
    }
}

template<unsigned Slots,bool Deep,unsigned Focus=0>
static void pairedProgress() {
    using Read=WaveTransfer<Deep,true,false,!Deep,Slots,false,Focus!=0,0,Focus>;
    for (unsigned mode=0;mode<10;++mode) {
        auto storage=std::make_unique<CounterBus>();
        auto &d=*storage;
        Read w;
        d.scenario=mode;
        d.slot=w.slot=Slots-1;
        d.stride=w.slotSpan;
        d.seek=w.seek=0x40000;
        d.initial=d.payloadBytes=w.limit;
        d.reg(0x24800)=0x402;
        d.extent=Read::extent;d.verifyBulkHead=Read::bulkWindow;
        w.resuming=w.liveRefWindow=w.traceLive=w.pairedProgress=true;
        assert(w.liveSeek() && w.begin());
        exerciseCounter(d,w);
    }
    Read w;
    w.pairedProgress=true;
    w.resuming=true;
    assert(!w.begin());
    w.liveRefWindow=true;
    assert(!w.begin());
    w.traceLive=w.traceBuffer=true;
    assert(!w.begin());
}

int main() {
    pairedProgress<1,false>();pairedProgress<1,true>();
    pairedProgress<2,false>();pairedProgress<2,true>();
    pairedProgress<1,true,PXIeLiveRefMediumBytes>();pairedProgress<1,true,PXIeLiveRefLongBytes>();
    pairedProgress<2,true,PXIeLiveRefMediumBytes>();pairedProgress<2,true,PXIeLiveRefLongBytes>();
    puts("Paired Live TTC: 80 cases, four window sizes, one and two slots");
    stoppedSeek<2>(); stoppedSeek<4>(); stoppedSeek<8>(); stoppedSeek<16>();
    for (unsigned mode=0;mode<10;++mode) {
        auto storage=std::make_unique<CounterBus>();
        auto &d=*storage;
        d.scenario=mode;
        Wave w;
        w.traceBuffer=true;
        assert(w.begin());
        exerciseCounter(d,w);
    }
    puts("Buffer TTC: short bursts, repeated counts, fast completion, regression and timeout passed");
}
