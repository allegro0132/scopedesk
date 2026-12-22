#include "wave_bus.hpp"

// Reject truncation, address wrap, partial CPU overlap and aliasing of the
// additional 48 KiB. None of these layouts can reach the first BAR write.
struct MalformedWindow : WaveBus {
    unsigned kind=0;
    uint32_t allocate(unsigned i,bool list,Mapping &m) {
        auto rc=LinkBus::allocate(i,list,m);
        if (kind==1 && i==1) m.bytes=data[0]+3*page;
        if (kind==2 && !i) m.capacity=page;
        if (kind==3 && i==1) m.capacity=Wave::extent;
        return rc;
    }
    uint32_t prepare(unsigned i,Mapping &m) {
        auto rc=LinkBus::prepare(i,m);
        if (kind==4 && !i) m.parts[0].bytes=page;
        if (kind==5 && !i) m.parts[0].address=0xffffc000;
        if (kind==6 && i==1) m.parts[0].address=input+2*page;
        if (kind==7 && !i) m.parts[0].bytes=Wave::extent+128;
        return rc;
    }
};

// The real B-side request was in slot 3 at offset 0x745a580. Neither
// these supplied observations nor a reconciled seek identify its cause.
static void jointSeekChecks() {
    using Window=WaveTransfer<true,true,false,false,4>;
    struct Bus:WaveBus {
        unsigned first=0,second=0,late=0;
        uint32_t after=0x13, confirm=0xd3,otherwise=0;
        bool stalled=false, unplug=false;
        void MemoryRead32(unsigned bar,unsigned a,uint32_t *v) {
            WaveBus::MemoryRead32(bar,a,v);
            if (a!=0x21030 || seeks!=3 || stops || *v==UINT32_MAX) return;
            assert(cmd==2 && !grants && !starts && !issues && !startedOnce && reg(0x24810)==0);
            if (readyReads==first || readyReads==second) *v=0x53;
            else if (readyReads>first) {
                *v=stalled ? 0xc7 : (readyReads==first+1 ? after:confirm);
                if (otherwise && readyReads==first+1) *v=otherwise;
            } else *v=0xd3;
            if (readyReads==late) time+=11000;
            if (unplug && readyReads==first) live=false;
        }
    };
    unsigned passed=0,rejected=0;
    for (unsigned a:{0x13,0x93,0xd3}) for (unsigned b:{0x13,0x93,0xd3})
    for (unsigned first:{1,2}) for (unsigned kind=0;kind<11;++kind) {
        Window w;
        Bus d;
        d.first=first;
        d.after=a;
        d.confirm=b;
        d.slot=w.slot=3;
        d.stride=w.slotSpan;
        d.seek=w.seek=0x745a580;
        d.initial=d.payloadBytes=w.limit;
        d.reg(0x24800)=0x402;
        w.resuming=true;
        w.jointWindow=kind!=1;
        if (kind==2) d.second=first+1;
        if (kind==3) d.second=first+2;
        if (kind==4) d.late=first;
        if (kind==5) d.late=first+2;
        if (kind==6) d.stalled=true;
        if (kind==7) d.otherwise=0x1b;
        if (kind==8) d.confirm=0x17;
        if (kind==9) d.unplug=true;
        if (kind==10) d.endStatus=0x53;
        assert(w.begin());
        Test t(&d,7,d,d,w.bus,&w);
        t.run(true);
        assert(d.seeks==3 && !w.seekReady(0x53));
        if (!kind) {
            assert(w.ok() && w.deferred53 && w.seekPolls==2);
            assert(w.firstSeek==a && w.controller==b && d.readyReads==first+3);
            uint64_t proof[16]{};
            w.details(proof);
            assert((proof[6]&0xffff)==0x8002 && (proof[6]>>16)==((uint64_t(b)<<16)|a));
            assert(d.grants==1 && d.issues==1 && d.starts==1 && !d.cmd);
            w.jointWindow=false;
            assert(!w.ok());
            w.jointWindow=true;
            w.seekPolls=1;
            assert(!w.ok());
            w.seekPolls=257;
            assert(!w.ok());
            ++passed;
        } else {
            assert(!w.ok() && w.seekPolls<=256);
            if (kind!=10) assert(!d.startedOnce && !d.grants && !d.issues && !d.starts);
            if (kind==1) assert(!w.deferred53 && w.bus.errorAt==0x21030 && w.bus.errorValue==0x53);
            if (kind==6) assert(w.seekPolls==256);
            ++rejected;
        }
    }
    Window noPrior;
    noPrior.jointWindow=true;
    assert(!noPrior.begin());
    WaveTransfer<true,true,false,false,8> eight;
    eight.resuming=eight.jointWindow=true;
    assert(!eight.begin());
    WaveTransfer<false,true,false,true,4> witness;
    witness.resuming=witness.jointWindow=true;
    assert(!witness.begin());
    printf("Joint seek: %u readiness pairs, %u refusals, fixed 0x1f45a580, no double grant\n",passed,rejected);
}

int main() {
    jointSeekChecks();
    for (unsigned test=1;test<=7;test++) {
        MalformedWindow bad; bad.kind=test;
        Wave w;
        assert(w.begin());
        Test t(&bad,7,bad,bad,w.bus,&w);
        t.run(true);
        assert(!w.ok() && !bad.cmd && !bad.startedOnce && !bad.writes && bad.prepared==bad.completed);
    }
    if constexpr (PXIeRecordWaitReference) {
        for (auto seek: {0u,128u,1920u,8192u,PXIeRecordStride-Wave::limit}) {
            WaveBus b;
            b.seek=seek;
            auto w=b.run();
            assert(w.ok());
        }
        for (auto seek: {1u,127u,UINT32_MAX,PXIeRecordStride-Wave::limit+128}) {
            Wave w;
            w.seek=seek;
            assert(!w.begin() && !w.bus.attempted);
        }
    }
    WaveBus bus;
    auto w=bus.run();
    assert(w.ok());
    assert(!bus.cmd && !bus.reg(0x24904) && !bus.reg(0x24818));
    unsigned trials=8;
    for (uint64_t sel=0;sel<=512;++sel) {
        uint32_t index=3, op=0;
        const auto x=sel%PXIeWaveSelectorStride;
        const bool valid=sel<512 && ((x>=34 && x<=36) || (x>=64 && x<=193));
        assert(Wave::select(sel,index,op)==valid);
        if (valid) assert(index==sel/PXIeWaveSelectorStride && op==x);
    }
    {
        uint32_t index=9,op=9;
        assert(!Wave::select(UINT64_MAX,index,op));
        assert(!Wave::select((uint64_t(1)<<32)+34,index,op));
        Wave invalid;
        invalid.slot=2;
        assert(!invalid.begin());
        assert(!w.patternValid());
        for (unsigned i=0;i<Wave::words;++i)
            w.payload[i]=(i%11==7 ? 0xd540d540d540d540ull : 0x7fc07fc07fc07fc0ull);
        assert(w.patternValid() && !w.normalValid() && w.qualified()==!PXIeRecordNormalADC);
        for (unsigned i=0;i<Wave::words;++i) {
            w.payload[i]^=1;
            assert(!w.patternValid());
            w.payload[i]^=1;
        }
    }
    {
        for (auto &p:w.payload) p=0x0040004000400040ull;
        assert(!w.normalValid());
        w.payload[0]=0xffc0000000400080ull;
        assert(w.normalValid() && w.qualified()==bool(PXIeRecordNormalADC));
        for (unsigned i=0;i<Wave::words;++i) {
            w.payload[i]^=1ull<<48;
            assert(!w.normalValid());
            w.payload[i]^=1ull<<48;
        }
    }
    for (auto state:{0x402u,0x40402u,0x401u,0x400u,0x40au,0x4402u}) {
        WaveBus follow;
        follow.slot=1;
        follow.reg(0x24800)=state;
        auto next=follow.run();
        assert(next.ok()==(state==0x402 || state==0x40402));
        if (!next.ok()) assert(!follow.startedOnce && !follow.grants && !follow.seeks);
        ++trials;
    }
    for (auto address:{0x2160,0x2260}) for (auto bit:{err,last}) {
        WaveBus bad; bad.slot=1; bad.reg(0x24800)=0x402; bad.reg(address)|=bit;
        assert(!bad.run().ok() && !bad.startedOnce && !bad.seeks);
        ++trials;
    }
    WaveBus first;
    first.reg(0x24800)=0x402;
    assert(!first.run().ok() && !first.startedOnce);
    for (unsigned i=1;i<=24;++i) {
        WaveBus b; b.slot=1; b.reg(0x24800)=0x402; b.fault=i;
        assert(!b.run().ok());
        ++trials;
    }
    for (unsigned seek:{0x13,0x93,0xd3}) for (unsigned confirm:{0x13,0x93,0xd3})
    for (unsigned end:{0x13,0xd3}) {
        WaveBus b; b.seekStatus=seek; b.confirmStatus=confirm; b.endStatus=end;
        auto actual=b.run();
        assert(actual.ok() && actual.firstSeek==seek && actual.controller==confirm && actual.finalController==end);
        ++trials;
    }
    for (unsigned seek:{0x13,0x93,0xd3}) for (unsigned wait:{1,2,16}) {
        WaveBus b; b.slot=1; b.reg(0x24800)=0x402; b.busyReads=wait; b.seekStatus=seek;
        auto actual=b.run();
        assert(actual.ok() && actual.controller==seek && actual.seekPolls==wait+1 &&
               b.readyReads==wait+3 && b.seeks==3 && b.issues==1);
        ++trials;
    }
    WaveBus late; late.endStatus=0x93;
    assert(!late.run().ok());
    for (unsigned bad:{0x03,0x53,0xdb,0x1b,0x113,0x17,0xc7}) {
        WaveBus pair; pair.seekStatus=0x93; pair.confirmStatus=bad;
        assert(!pair.run().ok() && !pair.startedOnce && !pair.grants && !pair.issues);
        WaveBus b; b.seekStatus=bad;
        assert(!b.run().ok() && !b.startedOnce && !b.grants && !b.issues);
        ++trials;
    }
    for (unsigned i=1;i<=24;++i) {
        WaveBus b; b.fault=i;
        auto s=b.run();
        assert(!s.ok() && s.bus.fault!=Fault::none);
        ++trials;
    }
    for (unsigned i=1;i<=bus.io;++i) {
        WaveBus b; b.gone=i; assert(!b.run().ok()); ++trials;
        WaveBus c; c.offline=i; (void)c.run(); ++trials;
    }
    for (unsigned i=1;i<=bus.writes;++i) {
        WaveBus b; b.lost=i; (void)b.run(); ++trials;
    }
    for (unsigned i=1;i<=9;++i) {
        WaveBus b; b.fail=i; assert(!b.run().ok()); ++trials;
    }
    for (unsigned i=1;i<=3;++i) {
        WaveBus b; b.corrupt=i; assert(!b.run().ok()); ++trials;
    }
    for (unsigned i=1;i<=4;++i) {
        WaveBus b; b.badCfg=i; assert(!b.run().ok()); ++trials;
    }
    for (auto a:{0x24904,0x24818,0x24810,0x26800,0x24800}) {
        WaveBus b; b.reg(a)=8; assert(!b.run().ok() && !b.startedOnce); ++trials;
    }
    WaveBus n;
    n.reg(0x24904)=0x1000;
    n.noEcho=true;
    n.finalEmpty=false;
    assert(n.run().ok() && !n.routes);
    ++trials;
    printf("Waveform: %u scenarios, %u B cap, %u reads, %u writes\n",trials,Wave::limit,bus.io,bus.writes);
}
