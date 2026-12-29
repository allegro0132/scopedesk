#include "joint_pages.hpp"
#ifdef PXIE_TEST_BUFFER_TRACE
#include "trim_bus.hpp"
#endif

static void trial(std::ofstream *file,unsigned failA=0,unsigned failB=0,bool moved=false,unsigned key=33,unsigned issue=0,
                  unsigned mA=500,unsigned kA=300,unsigned mB=100,unsigned kB=175,
                  bool previewOnly=false) {
#ifdef PXIE_TEST_BUFFER_TRACE
    auto cal=terminatedBands(withBands(fixture()));
    auto table=terminatedBands(withBands(fixture(500)));
#else
    auto cal=withBands(tableFixture());
    auto table=withBands(withCaps(tableFixture(),0,0x72a8,0x4193));
#endif
    auto sweep=frontCheck(cal,mA,kA),otherSweep=frontCheck(table,mB,kB);
    if (file) {
        auto write=[&](const AnalogCal &c,const analog::Sweep &s,unsigned id) {
            const uint64_t preset[]={s.profile.rangeMV,s.profile.bandMHz};
            file->write(reinterpret_cast<const char *>(preset),sizeof preset);
            uint64_t meta[16]{};
            s.encode(meta,id);
            file->write(reinterpret_cast<const char *>(meta),sizeof meta);
            for (auto &f:s.frame) file->write(reinterpret_cast<const char *>(f.raw),sizeof f.raw);
            file->write(reinterpret_cast<const char *>(c.image),sizeof c.image);
#ifdef PXIE_TEST_BUFFER_TRACE
            auto chip=std::make_unique<Chip>();
            auto trim=exercise(*chip,c,true);
            trim.encode(meta,id);
            file->write(reinterpret_cast<const char *>(meta),sizeof meta);
#endif
        };
        write(cal,sweep,456); write(table,otherSweep,457);
    }
    auto sender=std::make_unique<co::Controller>();
    auto sink=std::make_unique<co::Controller>();
    ExportBus a;
    a.board.spanMV=mA; a.board.bandMHz=kA;
    a.board.channel=(key-1)&1;
    a.board.rising=((key-1)&2)==0;
    ListenerBus b;
    b.issue=issue;
    b.serial.spanMV=mB; b.serial.bandMHz=kB;
    if (issue==12) b.reg(0x2058)=1;
    if (issue==13) ++otherSweep.profile.cap[1];
    auto preview=std::make_unique<fast::Page>();
    b.preview=preview.get();
    PXIeBarrier spare[2]={};
    auto phase=fast::Phase::fresh, other=phase;
    assert(sender->begin(phase,456) && !sender->begin(phase,456));
    unsigned closed=0;
    auto release=[&](auto *p,const auto &status) {
        assert(!p->cmd && !(status.flags&topaz::dma::link::retained));
        ++closed;
    };
    auto start=[&] {
        return sender->endpoint.acquire(&a,7,a,&a.board.available,true,&cal,&sweep,
                                        &a.readyGate,&a.ack,a,release,{(key<<8)|2u},spare,spare+1,preview.get(),456);
    };
    assert(start() && !start() && closed==1);
    const auto chosen=sender->endpoint.report();
    assert(chosen.channel==a.board.channel && chosen.rising==a.board.rising && chosen.selection==key);
    const auto &h=sender->endpoint.order;
    b.time=b.board.time=850000;
    b.canEnter=h.armed.opened+200;
    b.canRestore=h.masterOff+120000;
    if (issue==10) b.enter.waiting=1;
    b.canRelease=h.returned.opened+200;
    b.board.incoming[0]=a.edge[0]; b.board.incoming[1]=a.edge[1];
    PXIeBarrier ready{};
    assert(sink->begin(other,457));
    const auto ok=sink->endpoint.acquire(&b,7,b,&b.board.available,false,&table,&otherSweep,&ready,&b.page,b,release,{3},
                                         &b.enter,&b.retire,preview.get(),457);
    const auto &f=sink->endpoint.front;
    assert(!b.cmd && closed==2 && !b.board.txWrites && !b.board.arm && b.board.reg(0x2024c)==2);
    if (issue) {
        assert(!ok && !sink->endpoint.ready());
        if (issue<=5 || issue>=10) assert(!b.grants && !b.seen);
        return;
    }
    if (!ok) std::fprintf(stderr,"front failure phase %u error %u at %x checks %u writes %u gate %llu %llu end %llu control %u at %x\n",f.phase,f.failure,f.at,f.checks,f.writes,
               (unsigned long long)f.before.confirmed,(unsigned long long)f.after.confirmed,
               (unsigned long long)f.ended,unsigned(sink->endpoint.sink.control.error),sink->endpoint.sink.control.errorAt);
    assert(ok && f.complete && b.idleChecks==3 && b.serial.source==0x80 && b.serial.selectors==4);
    assert(uint32_t(f.words[3])!=20 || (f.words[4]>>32)==276);
    assert(f.words[9]<=h.armed.opened && f.words[10]>=h.armed.opened && f.words[11]<=h.returned.confirmed &&
           f.words[12]>=h.masterOff && f.words[13]>=f.words[12] && b.seen<f.writes);
    for (unsigned i=0;i<2;++i) assert(!b.serial.cap[i] && b.serial.codes[i]==0x8000);
    assert(sink->endpoint.report().selection==0 && sink->endpoint.report().channel==2);
    assert(closed==2 && PXIeWaiting(&ready)==sink->endpoint.sink.slots[0].first);
    const auto &x=sender->endpoint.timing;
    const auto &y=sink->endpoint.timing;
    fast::CoupledIndex index;
    assert(index.parse(x.events,x.changed,sender->endpoint.edge.bounds,y.events,y.changed) && index.sameSpacing());
    if (previewOnly) return;
    readSlots(*sender,phase,index.source,file,failA);
    if (!failA) readSlots(*sink,other,index.receiver.slots,file,failB,moved);
}

int main(int argc,char **argv) {
    {
        namespace fw=topaz::analog::fullRate;
        using Exit=fw::ReadbackExit;
        using P=fw::Phase;
        using F=fw::Failure;
        fw::Controller::LastRead failed{};
        failed.at=0x21030;
        failed.phase=13;
        failed.fault=28;
        failed.busFlags=0xc0;
        failed.flags=0x481;
        const auto stopped=fw::readbackExit(true,false,true,P::reading,F::none,Exit::none,failed);
        assert(stopped==Exit::stopped);
        assert(fw::mayDropReadback(true,P::received,stopped,false));
        assert(!fw::mayDropReadback(true,P::reading,stopped,true));
        assert(!fw::mayDropReadback(false,P::reading,stopped,false));
        assert(!fw::mayDropReadback(true,P::fault,stopped,false));
        const auto aborted=fw::readbackExit(true,false,false,P::fault,F::transfer,stopped,failed);
        assert(aborted==Exit::beforeMaster && fw::mayDropReadback(true,P::fault,aborted,false));
        assert(!fw::mayDropReadback(true,P::fault,aborted,true));
        assert(fw::readbackExit(true,false,false,P::fault,F::transfer,Exit::none,failed)==Exit::none);
        assert(fw::readbackExit(true,true,false,P::fault,F::transfer,stopped,failed)==Exit::none);
        for (auto *k:{&failed.at,&failed.phase,&failed.fault,&failed.busFlags,&failed.flags,&failed.masterUS}) {
            ++*k;
            assert(fw::readbackExit(true,false,false,P::fault,F::transfer,stopped,failed)==Exit::none);
            --*k;
        }
    }
    assert(argc<=3);
    for (unsigned n=0;n<=69;++n) for (unsigned i=0;i<=255;++i) {
        co::Request req{(n<<8)|i};
        assert(req.accepts(true)==(n>=1 && n<=68 && i==2));
        assert(req.accepts(false)==(!n && i==3));
    }
    for (uint64_t n : {UINT64_MAX,(uint64_t(1)<<63)|0x2102,(uint64_t(1)<<40)|3}) {
        assert(!co::Request{n}.accepts(true) && !co::Request{n}.accepts(false));
    }
    const unsigned key=argc==3 ? unsigned(std::atoi(argv[2])):33;
    assert(key>=1 && key<=68);
    std::ofstream out;
    if (argc>=2) {
        out.open(argv[1],std::ios::out|std::ios::binary|std::ios::trunc);
        assert(out);
    }
#ifdef PXIE_TEST_BUFFER_TRACE
    assert(argc==2 && key==33);
    trial(&out,0,0,false,key,0,1000,20,1000,20);
#ifdef PXIE_TEST_JOINT_BLOCKS
    trial(nullptr,1);
    trial(nullptr,0,63);
    trial(nullptr,0,0,true);
#endif
    assert(out.good());
    return 0;
#endif
    trial(argc>=2 ? &out:nullptr,0,0,false,key);
    if (argc>=2) {
        assert(uint64_t(out.tellp())==2*(144+PXIeAnalogBytes+sizeof(AnalogCal::image)+8*(co::words+16)+sizeof(fast::Page)*fast::Page::total));
        out.close();
    }
    for (unsigned i=1;i<=13;++i) trial(nullptr,0,0,false,key,i);
    for (auto a:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u}) for (auto fa:{20u,175u,300u})
        for (auto b:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u}) for (auto fb:{20u,175u,300u})
            trial(nullptr,0,0,false,33+(a/100+b/100+fa+fb)%4,0,a,fa,b,fb,true);
    std::cout<<"900 independent sender and listener presets and 13 front-end faults checked\n";
    trial(nullptr,1);
    trial(nullptr,0,2);
    trial(nullptr,0,0,true);
    std::cout<<"Paired acquisition: four segments, sealed receipts, sequence rejection and passive-card checks passed\n";
}
