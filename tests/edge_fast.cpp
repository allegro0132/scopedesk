#include "edge_fast_bus.hpp"

static unsigned reads=0,engine=0,attempts=0,segments=0;
static void trial(const AnalogCal &cal,const analog::Sweep &sweep,bool second,
                  unsigned problem=0,unsigned loss=0,unsigned link=0,unsigned logic=0,unsigned scenario=0,unsigned signal=0) {
    ++attempts;
    FastBus d(second);
    d.problem=problem;
    d.board.lostAt=loss;
    d.gone=link;
    d.board.fault=logic;
    d.scenario=scenario;
    auto s=std::make_unique<fast::Session>();
    auto frame=std::make_unique<fast::Frame>();
    unsigned closed=0;
    auto acquire=[&] {
        return s->acquire(&d,7,d,&d.board.available,&cal,&sweep,analog::FullTrigger::standard(second),d,[&](auto *pool,const auto &){
            assert(!closed && pool==&d && !d.cmd);
            assert(!s->next(0,*frame,[](auto t,unsigned,unsigned,bool){return t;}));
            ++closed;
        });
    };
    bool ok=acquire();
    const unsigned n=d.board.access+d.board.writes+d.io+d.writes;
    assert(!acquire() && closed==1 && n==d.board.access+d.board.writes+d.io+d.writes);
    assert(!d.cmd && !d.board.pulses && d.board.armed<=1 && d.grants<=1 && !s->complete());
    if (problem || loss || link || logic || scenario) {
        if (ok) std::fprintf(stderr,"Unexpected acceptance %u %u %u %u %u\n",problem,loss,link,logic,scenario);
        assert(!ok);
        assert(!s->next(0,*frame,[](auto t,unsigned,unsigned,bool){assert(false); return t;}));
        if (problem==11) assert(!d.board.armed && !d.grants && !d.startedOnce);
        return;
    }
    if (!ok) {
        const auto &e=s->report();
        const auto &t=s->events();
        std::fprintf(stderr,"full-rate stage %u error %u at %x flags %x ratio %u timing %u ready %d e %d observed %u\n",
                     e.stage,unsigned(e.control.error),e.control.errorAt,e.control.flags,e.control.ratio,
                     unsigned(t.bus.fault),t.recordReady(),e.ok(),d.observed);
    }
    assert(ok && d.board.armed==1 && d.grants==1 && d.confirm==2 && d.observed==9);
    reads=d.board.access;
    engine=d.io;
    assert(s->report().control.ratio==1 && s->events().changed==10 && !s->framesRead());
    assert(!fast::timingOK(s->report(),s->events(),analog::FullTrigger::standard(!second)));
    assert(fast::TimingObservation::delta(0,1)==UINT32_MAX);
    assert(fast::TimingObservation::delta(uint64_t(UINT32_MAX)+7,0)==UINT32_MAX);
    for (unsigned i=0;i<2;++i) {
        fast::TimingObservation diag;
        auto capture=s->events();
        assert(diag.read(capture,i));
        const uint64_t tdc=capture.eventValue(5,i),ref=capture.eventValue(3,i);
        assert(diag.pre==ref-capture.eventValue(2,i) && diag.stop==capture.eventValue(4,i));
        assert(diag.phase==((tdc>>8)&15) && diag.early==((tdc>>12)<ref));
        assert(diag.coarseDistance==(diag.early ? ref-(tdc>>12) : (tdc>>12)-ref));
        assert(!diag.read(capture,2));
        capture.observed=72;
        assert(!diag.read(capture,i));
        capture.observed=80; capture.deferred=false;
        assert(!diag.read(capture,i));
    }
    AnalogAnchorWave small;
    DepthWave large;
    unsigned calls=0;
    auto get=[&](auto tag,unsigned slot,unsigned seek,bool resume) {
        using W=std::remove_const_t<std::remove_pointer_t<decltype(tag)>>;
        W *w;
        if constexpr (std::is_same_v<W,AnalogAnchorWave>) w=&small;
        else w=&large;
        assert(resume==(calls!=0) && !d.cmd && closed==1);
        ++calls;
        *w={};
        w->slot=slot; w->seek=seek; w->resuming=resume;
        StepBus bus;
        bus.second=second;
        bus.injection=signal;
        bus.initial=bus.payloadBytes=W::limit;
        bus.stride=W::slotSpan;
        bus.slot=slot;
        bus.seek=seek;
        if (resume) bus.reg(0x24800)=0x402;
        assert(w->begin());
        Test read(&bus,7,bus,bus,w->bus,w);
        read.run(true);
        assert(w->qualified() && bus.completed==3 && !bus.cmd && bus.stoppedOnce && bus.seeks==3);
        return w;
    };
    unsigned held=0;
    for (unsigned j=0;j<fast::Reader::total;++j) {
        assert(!s->next(j+1,*frame,get));
        if (!s->next(j,*frame,get)) {
            assert(signal && s->fault()==fast::Fault::response && !s->complete());
            const unsigned prior=calls;
            assert(!s->next(j+1,*frame,get) && calls==prior && s->signal(0)==nullptr);
            if (signal==9) assert(j+1==fast::Reader::total);
            else assert(j<fast::Reader::frames);
            return;
        }
        assert(frame->number==j && frame->segment==j/fast::Reader::frames);
        if (j%fast::Reader::frames) held+=frame->keep;
        else { assert(frame->parts==2 && frame->keep==16384); if (!signal) ++segments; }
    }
    assert(!s->next(fast::Reader::total,*frame,get) && s->complete() && held==2*fast::bytes);
    assert(!signal && s->signal(0) && s->signal(1) && !s->signal(2));
    assert(calls==s->transfers() && calls>=fast::Reader::total+4 && calls<=fast::Reader::total+6);
}

int main() {
    auto cal=tableFixture();
    AnalogBus bus;
    analog::Sweep sweep;
    analog::Qualify<AnalogBus,AnalogBus>(&bus,7,bus,sweep,&bus.available).run(&cal);
    assert(sweep.ok());
    for (bool second:{false,true}) {
        trial(cal,sweep,second);
        for (unsigned i=1;i<=9;++i) trial(cal,sweep,second,0,0,0,0,0,i);
        for (unsigned i=1;i<=10;++i) trial(cal,sweep,second,i);
        trial(tableFixture(59,179),sweep,second,11);
        trial(tableFixture(79,201),sweep,second,11);
        for (unsigned i=1;i<=reads;++i) trial(cal,sweep,second,0,i);
        for (unsigned i=1;i<=engine;++i) trial(cal,sweep,second,0,0,i);
        for (unsigned i=1;i<=15;++i) trial(cal,sweep,second,0,0,0,i);
        for (unsigned i=1;i<=8;++i) trial(cal,sweep,second,0,0,0,0,i);
    }
    std::printf("Full analog: %u trials, %u wrapped segments, deferred timing and completed-slot reads verified\n",attempts,segments);
}

