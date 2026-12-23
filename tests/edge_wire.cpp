#include "edge_fast_bus.hpp"
#include "../Driver/Tomic/TomicFullProtocol.hpp"
#include <fstream>
#include <cstring>

static void trial(const AnalogCal &cal,const analog::Sweep &sweep,bool second,std::ofstream *file,
                  unsigned inject=0,fast::Series *history=nullptr) {
    fast::Series local{};
    auto &series=history ? *history:local;
    const unsigned round=series.completed+1;
    const uint64_t prior=series.reference;
    const analog::FullTrigger request(second ? 66:33); // B1 rising at +40 mV
    FastBus d(second);
    d.board.rising=true;
    d.liveReceiver=true;
    const auto received=series.receiver;
    assert(received==(prior ? 0x3c076u:0u));
    d.idleRead=prior && round!=3 ? 0x3c076:2;
    if (prior) {
        d.expectedIdle=d.reg(0x24800)=round==3 ? 0x40402:0x402;
        d.reg(0x2160)=0x1000c001;
        d.reg(0x2260)=0x1000c002;
        d.oldCount=round==3 ? 0:2;
        d.oldTransfer=round==4 ? 0:80;
        d.firstTick=prior+200000;
    }
    d.board.spanMV=sweep.profile.rangeMV;
    auto controller=std::make_unique<fast::Controller>();
    auto s=&controller->session;
    auto batch=&controller->batch;
    auto page=std::make_unique<fast::Page>();
    uint64_t id=456+second,out[16]{};
    using fast::Phase;
    const auto initial=prior ? Phase::committed:Phase::fresh;
    Phase phase=initial;
    assert(fast::permits(phase,PXIeFullBegin) && !fast::permits(phase,PXIeFullPage));
    assert(!batch->bind(*s,id) && !controller->begin(phase,0,series) && phase==initial);
    assert(series.accepts(phase,((round-1u)<<16)+request.key));
    assert(controller->begin(phase,id,series) && !controller->begin(phase,id,series));
    assert(!fast::permits(phase,PXIeFullBegin) && !fast::permits(phase,PXIeTopazRecheck));
    unsigned closed=0;
    const bool acquired=s->acquire(&d,7,d,&d.board.available,&cal,&sweep,request,d,[&](auto *pool,const auto &){
        assert(!closed && pool==&d && !d.cmd);
        ++closed;
    },prior,controller->previousReceiver);
    if (!acquired) {
        const auto &r=s->report().control;
        const auto &t=s->events();
        std::fprintf(stderr,"round %u stage %u error %u @%x =%x / %x, DMA %u @%x, ready %d edge %d previous %llu\n",
            round,s->report().stage,unsigned(r.error),r.errorAt,r.errorValue,r.flags,unsigned(t.bus.fault),
            t.bus.errorAt,t.recordReady(),s->report().ok(),(unsigned long long)t.previousReference);
    }
    assert(acquired);
    assert(!batch->bind(*s,0) && controller->bootstrap(phase,*page,out) && !batch->bind(*s,id));
    assert(closed==1 && !s->complete() && !batch->accepted() && phase==Phase::reading);
    assert(std::memcmp(out,page.get(),sizeof out)==0 && out[1]==id);
    assert(out[4]==topaz::dma::pair(analog::packed(second,request.key),1));
    uint64_t capture[PXIeFullInitial]{};
    std::memcpy(capture,page.get(),sizeof capture);
    assert(capture[PXIeFullInitial-3]==round && capture[PXIeFullInitial-2]==prior &&
           capture[PXIeFullInitial-1]==topaz::dma::pair(d.oldCount,received));
    if (file) file->write(reinterpret_cast<const char *>(page.get()),PXIeFullInitial*8);
    unsigned calls=0;
    auto run=[&](auto &wave) {
        using W=std::remove_reference_t<decltype(wave)>;
        auto *w=&wave;
        assert(w->resuming==bool(prior || calls) && !d.cmd && closed==1 && !batch->mayRead(id,batch->delivered()+1));
        ++calls;
        if (inject==calls) {
            w->bus.phase=topaz::dma::link::Phase::transfer;
            w->bus.offset=0x24810;
            w->bus.flags=topaz::dma::link::restored;
            w->bus.masterUS=41;
            w->flags=W::granted;
            return w->bus.fail(topaz::dma::link::Fault::transfer);
        }
        StepBus bus;
        bus.second=second;
        bus.invertPolarity=second;
        bus.injection=0;
        bus.initial=bus.payloadBytes=W::limit;
        bus.stride=W::slotSpan;
        bus.slot=w->slot;
        bus.seek=w->seek;
        if (w->resuming) bus.reg(0x24800)=0x402;
        assert(w->begin());
        Test read(&bus,7,bus,bus,w->bus,w);
        read.run(true);
        assert(w->qualified() && bus.completed==3 && !bus.cmd && bus.stoppedOnce && bus.seeks==3);
        return true;
    };
    unsigned cumulative=0,split=0;
    for (unsigned seq=1;seq<=fast::Page::total;++seq) {
        auto next=[&](uint64_t token,unsigned number) {
            return controller->advance(phase,*page,token,number,out,run);
        };
        assert(!next(id,seq-1) && !next(id,seq+1));
        assert(!next(id+1,seq) && calls==cumulative && !controller->commit(phase,*page,id,107,out,series));
        assert(fast::permits(phase,PXIeFullPage) && !fast::permits(phase,PXIeFullCommit));
        if (!next(id,seq)) {
            assert(inject==calls && batch->aborted() && s->fault()==fast::Fault::transfer);
            assert(phase==Phase::fault && controller->error==fast::Failure::transfer);
            assert(!next(id,seq) && !next(id,seq+1));
            const auto &last=controller->last;
            assert(last.number==inject && last.at==0x24810 && last.masterUS==41 && last.flags==8);
            assert(last.phase==uint32_t(topaz::dma::link::Phase::transfer) &&
                   last.fault==uint32_t(topaz::dma::link::Fault::transfer) &&
                   last.busFlags==topaz::dma::link::restored);
            assert(!controller->commit(phase,*page,id,107,out,series) && !s->complete() && !batch->accepted() && inject==calls);
            const auto zero=std::make_unique<fast::Page>();
            assert(std::memcmp(page.get(),zero.get(),sizeof(*page))==0);
            return;
        }
        assert(!inject || calls<inject);
        assert(std::memcmp(page->receipt,out,sizeof out)==0);
        const auto *v=page->receipt;
        const unsigned count=calls-cumulative;
        assert(v[0]==topaz::dma::pair(PXIeStampAPI,fast::Page::marker) && v[1]==id &&
               v[2]==seq && v[3]==count && v[4]==seq*13 && v[5]==calls && v[9]==(seq==106));
        assert(count>=13 && count<=16);
        assert(v[13]==round && v[14]==prior && v[15]==topaz::dma::pair(d.oldCount,received));
        assert(v[10]==unsigned(second) && v[11]==1 && v[12]==request.key);
        for (unsigned i=0;i<count;++i) {
            const auto *h=page->transfers[i].header;
            assert(h[0]==v[0] && h[1]==id && uint32_t(h[2])==seq);
            assert((h[7]>>32)==cumulative+i && (h[2]>>32)/13==seq-1);
            assert((h[5]>>32)==((h[2]>>32)%689 ? fast::longSize:fast::shortSize));
            if (uint32_t(h[3])==1) ++split;
        }
        const fast::Physical zero{};
        for (unsigned i=count;i<16;++i)
            assert(!std::memcmp(&page->transfers[i],&zero,sizeof zero));
        assert(batch->delivered()==seq && !batch->accepted() && !batch->aborted());
        assert(!next(id,seq));
        if (file) file->write(reinterpret_cast<const char *>(page.get()),sizeof *page);
        cumulative=calls;
    }
    assert(!inject && split>=4 && split<=6 && calls==1378+split);
    assert(!controller->commit(phase,*page,id+1,107,out,series) && !controller->commit(phase,*page,id,106,out,series));
    assert(fast::permits(phase,PXIeFullCommit) && !fast::permits(phase,PXIeFullPage));
    assert(s->complete() && controller->commit(phase,*page,id,107,out,series) && batch->accepted());
    assert(series.receiver==0x3c076 && controller->previousReceiver==received &&
           s->report().before.input==d.idleRead && s->report().after.input==series.receiver);
    assert(series.completed==round && series.reference==s->events().eventValue(3,true) &&
           series.reference>prior && !series.matches(round,prior));
    assert(out[9]==2 && phase==Phase::committed && fast::permits(phase,PXIeTopazRecheck));
    assert(!controller->commit(phase,*page,id,107,out,series) && !controller->advance(phase,*page,id,107,out,run));
    assert(calls==cumulative && s->transfers()==calls);
    assert(controller->last.number==calls && controller->last.slot==1 && !controller->last.fault);
}

static void checkSeries() {
    using fast::Phase;
    constexpr uint64_t limit=uint64_t(1)<<61;
    for (unsigned n=0;n<=PXIeFullPasses;++n) {
        const auto phase=n ? Phase::committed:Phase::fresh;
        const fast::Series series{n,n ? 999u:0u};
        assert(!series.available(n ? Phase::fresh:Phase::committed));
        assert(!series.available(Phase::fault) && !series.available(Phase::received));
        assert(!series.accepts(phase,UINT64_MAX) && !series.accepts(phase,limit+1));
        for (unsigned ordinal=0;ordinal<=PXIeFullPasses;++ordinal) {
            for (unsigned k=0;k<65536;++k) {
                const auto id=(uint64_t(ordinal)<<16)|k;
                const bool allowed=n<PXIeFullPasses && n==ordinal && k>=1 && k<=68;
                assert(series.accepts(phase,id)==allowed);
                assert(!series.accepts(Phase::fault,id));
            }
        }
    }
    for (fast::Series bad:{fast::Series{1,0},{0,1},{1,limit},{2,UINT64_MAX},{UINT32_MAX,1}}) {
        assert(!bad.available(Phase::fresh) && !bad.available(Phase::committed));
    }
    topaz::dma::RecordEvents packets{};
    packets.deferred=true;
    for (unsigned n=0;n<128;++n) assert(packets.deferredBaseline(n)==(n<=40 && n%8==0));
    packets.previousReference=1;
    assert(!packets.deferredBaseline(0));
    packets.repeatedAnalog=true;
    for (unsigned n=0;n<128;++n) assert(packets.deferredBaseline(n)==(n==0 || n==80));
    for (unsigned x:{0u,1u,2u,0x4000u,0x3c075u,0x3c076u,0x3c077u,0x6000fu,UINT32_MAX}) {
        for (unsigned tx:{0u,1u}) for (unsigned route:{0u,15u,0x6000fu}) {
            analog::FullEdge proof{};
            proof.before={tx,x,route};
            assert(proof.admissibleRoute()==proof.before.safe());
            proof.control.rearmed=true;
            assert(proof.admissibleRoute()==proof.before.safe());
            proof.previousReceiver=0x3c076;
            const auto carry=x==0x3c076 && !tx && !route;
            assert(proof.admissibleRoute()==(carry || proof.before.safe()));
            assert(analog::idleReceiver(proof.before)==carry);
            proof.control.rearmed=false;
            assert(!proof.admissibleRoute());
            proof.control.rearmed=true;
            proof.previousReceiver=0x3c077;
            assert(!proof.admissibleRoute());
            analog::Edge shortEdge{};
            shortEdge.before=proof.before;
            shortEdge.previousReceiver=0x3c076;
            shortEdge.control.rearmed=true;
            assert(!shortEdge.admissibleRoute());
        }
    }
    packets.previousReference=limit;
    assert(!packets.deferredBaseline(80));
}

static void failRearm(const AnalogCal &cal,const analog::Sweep &sweep) {
    using fast::Phase;
    constexpr uint64_t prior=2000000;
    for (unsigned issue=0;issue<17;++issue) {
        FastBus d(false);
        d.expectedIdle=d.reg(0x24800)=0x402;
        d.reg(0x2160)=0x1000c001;
        d.reg(0x2260)=0x1000c002;
        d.oldCount=2;
        d.oldTransfer=80;
        d.firstTick=prior+200000;
        switch (issue) {
        case 0: d.oldTransfer=16; break;
        case 1: d.oldTransfer=79; break;
        case 2: d.oldTransfer=88; break;
        case 3: d.oldCount=1; break;
        case 4: d.oldCount=3; break;
        case 5: d.oldProgress=8; break;
        case 6: d.oldProgress=1; d.oldCount=0; break;
        case 7: d.scenario=1; break;
        case 8: d.firstTick=prior-1; break;
        case 9: d.firstTick=prior; break;
        case 10: d.firstTick=prior+PXIeCrossPostTicks-1; break;
        case 11: d.problem=9; break;
        case 12: d.liveReceiver=true; d.idleRead=0x3c076; break;
        case 13: d.liveReceiver=true; d.idleRead=0x3c077; break;
        case 14: d.liveReceiver=true; d.idleRead=0x3c076; d.board.reg(trig::mux)=15; break;
        case 15: d.liveReceiver=true; d.idleRead=0x3c076; d.board.fault=1; break;
        case 16: d.liveReceiver=true; d.idleRead=0x46; break;
        }
        auto run=std::make_unique<fast::Controller>();
        fast::Series series{1,prior,issue>=13 ? 0x3c076u:0u};
        Phase phase=Phase::committed;
        assert(run->begin(phase,456,series));
        unsigned closed=0;
        auto release=[&](auto *pool,const auto &) { assert(pool==&d && !d.cmd); ++closed; };
        auto &s=run->session;
        auto attempt=[&] { return s.acquire(&d,7,d,&d.board.available,&cal,&sweep,
                                             analog::FullTrigger(33),d,release,prior,run->previousReceiver); };
        assert(!attempt() && !attempt() && closed==1 && !s.ready() && !s.complete() && !s.transfers());
        assert(!d.board.pulses && !d.cmd && !d.installed && !d.board.cmd);
        if (issue>=12) assert(s.report().control.error==topaz::record::Error::unsafe &&
            s.report().control.errorAt==trig::mux && s.report().stage==1 && !s.report().serialWrites);
        if (issue<8 || issue>=12) assert(!d.startedOnce && !d.grants);
        else assert(d.startedOnce && d.grants==1);
        auto page=std::make_unique<fast::Page>();
        uint64_t out[16]{};
        page->receipt[0]=7;
        assert(!run->bootstrap(phase,*page,out) && phase==Phase::fault && !page->receipt[0]);
        assert(!series.available(phase) && !series.accepts(phase,0x10021));
        assert(!run->commit(phase,*page,456,107,out,series) && series.matches(2,prior));
    }
}

int main(int argc,char **argv) {
    checkSeries();
    assert(argc==2 || argc==3);
    for (auto p:{fast::Phase::arming,fast::Phase::reading,fast::Phase::received,fast::Phase::fault,fast::Phase::committed}) {
        for (unsigned n=0;n<0x60000;++n) {
            bool allowed=n==PXIeTopazQuery || n==PXIeAnalogQuery || n==PXIeAnalogPage ||
                n==PXIeTrimQuery || n==PXIeCalibrationQuery || (n>=PXIeCalibrationFirst && n<PXIeCalibrationFirst+8) ||
                (p==fast::Phase::reading && n==PXIeFullPage) || (p==fast::Phase::received && n==PXIeFullCommit) ||
                (p==fast::Phase::committed && (n==PXIeTopazRecheck || n==PXIeFullBegin));
            assert(allowed==fast::permits(p,n));
            const bool paired=(allowed && !(n>=PXIeFullBegin && n<=PXIeFullCommit)) ||
                (p==fast::Phase::reading && n==PXIeJointPage) ||
                (p==fast::Phase::received && n==PXIeJointCommit);
            assert(paired==fast::permits(p,n,true));
            const bool quad=(allowed && !(n>=PXIeFullBegin && n<=PXIeFullCommit)) ||
                (p==fast::Phase::reading && n==PXIeJointBurstPage) ||
                (p==fast::Phase::received && n==PXIeJointBurstCommit);
            assert(quad==fast::permits(p,n,true,4) && !fast::permits(p,n,false,4));
            for (unsigned steps:{8,16}) {
                const bool train=(allowed && !(n>=PXIeFullBegin && n<=PXIeFullCommit)) ||
                    (p==fast::Phase::reading && n==(steps==8 ? PXIeJointEightPage:PXIeJointSixteenPage)) ||
                    (p==fast::Phase::received && n==(steps==8 ? PXIeJointEightCommit:PXIeJointSixteenCommit));
                assert(train==fast::permits(p,n,true,steps));
                assert(!fast::permits(p,n,false,steps) && !fast::permits(p,n,true,steps,4));
            }
            for (unsigned bad:{1,2,3,5,7,9,12,15,17}) assert(!fast::permits(p,n,true,bad));
            for (unsigned count:{4,8,16}) {
                const bool fixed=(allowed && !(n>=PXIeFullBegin && n<=PXIeFullCommit)) ||
                    (p==fast::Phase::reading && n==(count==4 ? PXIeJointFourPage:
                        count==8 ? PXIeJointInputEightPage:PXIeJointInputSixteenPage)) ||
                    (p==fast::Phase::received && n==(count==4 ? PXIeJointFourCommit:
                        count==8 ? PXIeJointInputEightCommit:PXIeJointInputSixteenCommit));
                assert(fixed==fast::permits(p,n,true,0,count));
                assert(!fast::permits(p,n,false,0,count) && !fast::permits(p,n,true,4,count));
            }
            for (unsigned bad:{1,2,3,5,7,9,12,15,17}) assert(!fast::permits(p,n,true,0,bad));
            assert(!fast::permits(fast::Phase::fresh,n,true));
            assert(fast::permits(fast::Phase::fresh,n)==(n!=PXIeClockAlign && n!=PXIeJointPage && n!=PXIeJointCommit &&
                   n!=PXIeJointBurstPage && n!=PXIeJointBurstCommit &&
                   n!=PXIeJointFourPage && n!=PXIeJointFourCommit &&
                   n!=PXIeJointEightPage && n!=PXIeJointEightCommit &&
                   n!=PXIeJointSixteenPage && n!=PXIeJointSixteenCommit &&
                   n!=PXIeJointInputEightPage && n!=PXIeJointInputEightCommit &&
                   n!=PXIeJointInputSixteenPage && n!=PXIeJointInputSixteenCommit &&
                                                          n!=PXIeFullPage && n!=PXIeFullCommit));
        }
    }
    auto cal=tableFixture();
    AnalogBus b;
    analog::Sweep sweep;
    analog::Qualify<AnalogBus,AnalogBus>(&b,7,b,sweep,&b.available).run(&cal);
    assert(sweep.ok());
    failRearm(cal,sweep);
    std::ofstream out(argv[1],std::ios::binary);
    fast::Series series{};
    trial(cal,sweep,false,&out,0,&series);
    for (unsigned i=2;i<=PXIeFullPasses;++i) trial(cal,sweep,false,nullptr,0,&series);
    assert(!series.available(fast::Phase::committed));
    {
        auto other=withCaps(cal,0,0x72a8,0x4193);
        AnalogBus wire;
        wire.spanMV=fixtureSpan(argc>2 ? argv[2]:nullptr);
        analog::Sweep adjusted;
        analog::Qualify<AnalogBus,AnalogBus>(&wire,7,wire,adjusted,&wire.available).run(&other,wire.spanMV);
        assert(adjusted.ok());
        fast::Series previous{};
        trial(other,adjusted,true,nullptr,0,&previous);
        trial(other,adjusted,true,&out,0,&previous);
    }
    out.close();
    assert(out);
    for (unsigned inject:{1u,2u,6u,13u,14u,15u,691u,692u,693u,1382u})
        trial(cal,sweep,true,nullptr,inject);
    std::printf("Full analog transport: 4 rounds, 212 saved pages, split transfers, 17 failed rearms and 10 interrupted sessions passed\n");
}


