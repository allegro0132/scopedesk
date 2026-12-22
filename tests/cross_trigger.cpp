#include "cross_bus.hpp"
#include "selector_echo.hpp"

template<bool S>
struct EchoBus: SyncBus<S> {
    selector_test::Injection inject;
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        SyncBus<S>::MemoryRead32(b,a,v);
        if (a==trig::tx) inject.read(v);
    }
};

unsigned tests=0;
template<bool S>
unsigned one(unsigned fault=0,unsigned loss=0,unsigned config=0,bool online=true,selector_test::Injection inject={}) {
    ++tests;
    EchoBus<S> pci;
    pci.inject=inject;
    pci.fault=fault; pci.gone=loss; pci.badCfg=config;
    cross::Evidence state;
    cross::Burst<S,EchoBus<S>,EchoBus<S>> burst(&pci,7,pci,state,&pci.available);
    auto signal=[&] {
        assert(!S && pci.arm && !pci.notices);
        ++pci.notices;
        return fault!=13;
    };
    const uint64_t peer=fault==14 ? 1 : fault==15 ? 1234567 : S ? 1001740 : 0;
    burst.run(online,signal,peer);
    if (fault==14 || fault==15) assert(!pci.armed && !pci.writes && !pci.cfg);
    const auto total=pci.io+pci.writes+pci.cfg;
    burst.run(true,signal);
    assert(state.attempted && state.control.finished && total==pci.io+pci.writes+pci.cfg);
    assert(pci.cmd==(config==2 ? 2 : 0) && pci.armed<=1 && pci.received<=2 && !pci.halfPulse);
    assert(S ? !pci.notices : (!pci.txWrites && pci.notices<=1));
    if (!loss && pci.txWrites) assert(pci.txWrites==3 && !pci.reg(trig::tx));
    if (inject.at) {
        assert(pci.inject.hit && !pci.armed && !pci.received && !pci.notices);
        assert(pci.txWrites==(S && inject.at==3 ? 3u:0u));
    }
    const bool ok=online && !fault && !loss && !config && !inject.at;
    auto &r=state.control;
    if (state.ready!=ok) fprintf(stderr,"source=%d fault=%u loss=%u cfg=%u ready=%d error=%u stage=%u flags=%x entered=%u passed=%u tx=%u\n",
        int(S),fault,loss,config,int(state.ready),unsigned(r.error),state.stage,r.flags,state.entered,state.passed,pci.txWrites);
    assert(state.ready==ok);
    if (ok) {
        assert(state.valid() && pci.armed==1 && !pci.arm && !pci.testMode && pci.muxWrites==3);
        uint64_t path[16],meta[16],trace[16],times[16];
        state.path(path); r.meta(meta); r.trace(trace); state.timestamps(times);
        meta[1]=cross::pair(r.flags,state.ready);
        trace[6]=cross::pair(PXIeRecordPoints,PXIeCrossStride);
        trace[7]=cross::pair(PXIeCrossDivisor,0);
        for (auto list:{path,meta,trace,times})
            for (unsigned i=0;i<16;++i) printf("%llu%s",(unsigned long long)list[i],i==15?"\n":" ");
        state.slots[1].done=0; assert(!state.valid()); state.slots[1].done=1;
        state.after.output=1; assert(!state.valid());
    }
    return pci.io;
}
template<bool S>
void suite(){
    auto n=one<S>();
    for (unsigned f=1;f<=15;++f) {
        if ((!S && (f==3 || f==4)) || (S && f==13)) continue;
        one<S>(f);
    }
    // Both ends check twice. Only the sender can check its enabled output.
    for (auto value:selector_test::echoes) for (unsigned at=1;at<=(S?3u:2u);++at)
        one<S>(0,0,0,true,{at,value});
    for (unsigned i=1;i<=n;++i) one<S>(0,i);
    one<S>(0,0,1); one<S>(0,0,2);one<S>(0,0,0,false);
}
int main(){
    suite<true>();suite<false>();
    printf("Reference pair: %u virtual trials, independent release, no DMA, receiver never drives\n",tests);
}

