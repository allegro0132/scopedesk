// Recreate the v285 A/400 cursor at physical ordinal 358. Read values
// after the first two are injected. No device or DriverKit object is opened.
#define PXIE_TEST_BULK 1
#define PXIE_TEST_LARGE 1
#include "stream_bus.hpp"

struct ControllerReads : Window {
    std::vector<unsigned> script;
    unsigned slow=0, unplug=0, invalidCommand=0, responses=0, checks=0, allWrites=0;
    bool waiting=false;
    void ConfigurationRead16(unsigned a,uint16_t *v) {
        Window::ConfigurationRead16(a,v);
        if (waiting) {
            waiting=false;
            ++checks;
            assert(cmd==2 && !installed);
            if (invalidCommand) *v=6;
        }
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        Window::MemoryRead32(b,a,v);
        if (a!=0x21030 || seeks!=3 || stops || *v==UINT32_MAX) return;
        assert(!grants && !starts && !issues && !startedOnce && !installed && cmd==2 && !reg(0x24810));
        if (!responses) allWrites=writes;
        else assert(writes==allWrites);
        ++responses;
        *v=responses<=script.size() ? script[responses-1]:0xc7;
        if (*v==0x53) waiting=true;
        if (slow==responses) time+=11000;
        if (unplug==responses) live=false;
    }
};

template<class W> static void run(unsigned index,std::vector<unsigned> script,bool accept,
        unsigned slow=0,unsigned unplug=0,bool badCommand=false,bool badEnd=false,bool rolling=false) {
    auto bus=std::make_unique<ControllerReads>();
    auto wave=std::make_unique<W>();
    auto &d=*bus;
    auto &w=*wave;
    w.activeWindow=w.resuming=w.circular=true;
    w.rollingWindow=rolling;
    w.streamBlock=index;
    const auto position=PXIeSweepAt(index,W::largeWindow);
    d.seek=w.seek=position.seek;
    d.lapBase=position.start-w.seek;
    d.extent=W::extent;
    d.initial=d.payloadBytes=W::limit;
    d.stride=PXIeRingStride;
    d.verifyBulkHead=true;
    d.reg(0x24800)=0x402;
    d.script=script;
    d.slow=slow;
    d.unplug=unplug;
    d.invalidCommand=badCommand;
    if (badEnd) d.endStatus=0x53;
    if (W::largeWindow && index==358)
        assert(position.start==692060160 && w.seek==155189248 && PXIeTurnWithin(index,694128768,829));
    assert(w.begin() && !w.seekReady(0x53));
    Test test(&d,7,d,d,w.bus,&w);
    test.run(true);
    assert(!d.cmd && d.seeks==3 && d.grants<=1 && d.starts<=1 && d.issues<=1);
    if (accept) {
        assert(w.qualified() && w.deferred53 && d.checks==1);
        assert(w.seekPolls>=2 && w.seekPolls<=256 && d.responses==script.size());
        assert(w.firstSeek==script[script.size()-2] && w.controller==script.back());
        assert(w.discardedSeek==(script[0]==0x53 ? 0:script[0]==0xc7 ? script[1]:script[0]));
        const auto discarded=w.discardedSeek;
        w.discardedSeek=0x53;
        assert(!w.ok());
        w.discardedSeek=discarded;
        assert(d.grants==1 && d.starts==1 && d.issues==1 && w.bus.count==W::limit);
        uint64_t proof[16]{};
        w.details(proof);
        assert((proof[6]&65535)==(0x8000|w.seekPolls));
        w.seekPolls=1;
        assert(!w.ok());
    } else {
        assert(!w.ok() && !w.qualified());
        if (!badEnd) assert(!d.grants && !d.starts && !d.issues && !w.bus.masterUS);
        if (script.size()==2 && !slow && !unplug && !badCommand) {
            assert(w.firstSeek==0x13 && w.controller==0x53 && w.bus.failedAt==Phase::configure &&
                   w.bus.fault==Fault::prerequisite && w.bus.flags==0xc0 && w.flags==0x481);
        }
    }
}

int main() {
#ifdef PXIE_SEEK_BASELINE
    run<LargeWave>(358,{0x13,0x53},false);
    std::puts("A ordinal 358 reproduced: controller 0x13/0x53, flags 0x481, stage 13 fault 28, no master or credit");
#else
    for (unsigned a:{0x13,0x93,0xd3}) for (unsigned b:{0x13,0x93,0xd3}) {
        run<LargeWave>(358,{0x13,0x53,a,b},true);
        run<LargeWave>(358,{0x53,a,b},true);
        run<LargeWave>(358,{0xc7,0x93,0x53,0xc7,a,b},true);
        run<LargeWave>(358,{0x13,0x53,0x53,a,b},false);
        run<LargeWave>(358,{0x13,0x53,a,0x53},false);
        run<LargeWave>(358,{0x53,a,0x53},false);
        run<LargeWave>(358,{0x13,0x53,a,b},false,0,0,true);
        run<LargeWave>(358,{0x13,0x53,a,b},false,0,0,false,true);
        for (unsigned at:{2,3,4}) run<LargeWave>(358,{0x13,0x53,a,b},false,at);
        run<BulkWave>(22,{0x13,0x53,a,b},true,0,0,false,false,true);
        run<BulkWave>(214,{0x53,a,b},true,0,0,false,false,true);
        run<BulkWave>(22,{0xc7,0xd3,0x53,0xc7,a,b},true,0,0,false,false,true);
        run<BulkWave>(22,{0x13,0x53,0x53,a,b},false,0,0,false,false,true);
        run<BulkWave>(22,{0x13,0x53,a,0x53},false,0,0,false,false,true);
        run<BulkWave>(22,{0x53,a,0x53},false,0,0,false,false,true);
        run<BulkWave>(22,{0x13,0x53,a,b},false,0,0,true,false,true);
        run<BulkWave>(22,{0x13,0x53,a,b},false,0,0,false,true,true);
        for (unsigned at:{2,3,4}) run<BulkWave>(22,{0x13,0x53,a,b},false,at,0,false,false,true);
    }
    for (unsigned x:{0x03u,0x1bu,0x113u,0xffffffffu}) {
        run<LargeWave>(358,{0x13,0x53,x,0x13},false);
        run<LargeWave>(358,{0x13,0x53,0x13,x},false);
        run<BulkWave>(22,{0x13,0x53,x,0x13},false,0,0,false,false,true);
        run<BulkWave>(22,{0x13,0x53,0x13,x},false,0,0,false,false,true);
    }
    run<LargeWave>(358,{0x13,0x53,0xc7},false);
    run<LargeWave>(358,{0x13,0x53,0x13,0xd3},false,0,2);
    run<BulkWave>(358,{0x13,0x53},false);
    run<BulkWave>(22,{0x13,0x53,0xc7},false,0,0,false,false,true);
    run<BulkWave>(22,{0x13,0x53,0x13,0xd3},false,0,2,false,false,true);
    auto invalid=std::make_unique<BulkWave>();
    invalid->activeWindow=invalid->rollingWindow=true;
    invalid->seek=0;
    assert(!invalid->validSeek() && !invalid->begin());
    invalid->discardedSeek=0x13;
    invalid->resetStreamWindow();
    assert(!invalid->rollingWindow && !invalid->discardedSeek);
    std::puts("Confirmed large and rolling seeks: two fresh reads after one deferral, legacy small readers strict");
#endif
}
