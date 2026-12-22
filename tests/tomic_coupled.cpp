#include "tomic_coupled_bus.hpp"

static unsigned tests=0;
static void receive(const ExportBus &a,const co::Handoff &h,const analog::FullEdge &e,
                    const topaz::dma::RecordEvents &timing,unsigned mode) {
    ++tests;
    ReceiverBus d;
    auto &p=d.board;
    d.time=p.time=h.armed.opened+200;
    d.mode=mode;
    d.canRelease=h.returned.opened+200;
    p.incoming[0]=a.edge[0];
    p.incoming[1]=a.edge[1]+(mode==5 ? 1000:0);
    if (mode==1) p.fault=5;
    auto notify=[&] {
        assert(p.arm && !p.notices && d.enabled && !d.grants);
        ++p.notices;
        return true;
    };
    cross::Evidence observation{};
    cross::Burst<false,ReceiverBus,ReceiverBus> detector(&d,7,d,observation,&p.available);
    co::Sink<ReceiverBus,ReceiverBus,decltype(notify)> run(detector,notify);
    cross::Barrier gate{&d.page};
    if (mode!=6) run.barrier=&gate;
    run.run(true,d);
    fast::Receiver plan;
    assert(!d.cmd && !p.txWrites && !p.halfPulse);
    if (mode && mode!=5) {
        assert(!co::validateReceiver(observation,run,plan));
        if (mode!=4) assert(!d.grants);
        return;
    }
    assert(co::validateReceiver(observation,run,plan));
    assert(observation.slots[0].first<h.armed.confirmed &&
           observation.masterStart>=h.released && observation.finishedAt<h.returned.confirmed &&
           h.returned.confirmed<=a.masterOn && observation.masterReleased<=a.masterOn);
    assert(!cross::routed(run)); // Old one-wrap digital reader cannot accept this.
    fast::CoupledIndex paired;
    const bool match=paired.parse(timing.events,timing.changed,e.bounds,run.events,run.changed);
    if (mode==5) { assert(!match);return; }
    assert(match && paired.sameSpacing() && plan.slots.record[1].written>5ull*fast::slot);
    assert(paired.source.record[1].tdc && !paired.receiver.slots.record[1].tdc);
    auto bad=observation;
    bad.masterStart=h.released-1;
    assert(!co::validateReceiver(bad,run,plan));
    bad=observation;
    bad.slots[0].raw=fast::slot;
    assert(!co::validateReceiver(bad,run,plan));
    std::cout<<"Receiver waits "<<observation.control.polls<<" polls, interval "
             <<paired.sourceInterval<<" ticks, output released before B then A DMA\n";
}

static void trial(const AnalogCal &cal,const analog::Sweep &sweep,unsigned mode,unsigned reverse=0,unsigned key=33) {
    ++tests;
    ExportBus d;
    d.mode=mode; d.board.reverseFault=reverse;
    d.board.channel=(key-1)&1;
    d.board.rising=((key-1)&2)==0;
    analog::FullEdge e{};
    using Source=co::Source<ExportBus,ExportBus>;
    Source::Observer b(&d,7,d,e,&d.board.available);
    Source run(b);
    auto &h=run.reference;
    h.armed.page=&d.readyGate;
    h.returned.page=mode==9 ? &d.readyGate:&d.ack;
    if (mode==10) d.readyGate.waiting=120;
    if (mode==11) d.ack.released=UINT64_MAX;
    run.run(&cal,&sweep,analog::FullTrigger(key),d);
    assert(!d.cmd && !d.board.pulses && !d.board.reg(trig::tx));
    if (mode || reverse) {
        assert(!d.masterOn && !d.startedOnce && !h.valid() && !e.ok());
        assert(d.tx==0 || d.tx==3);
        return;
    }
    assert(h.valid() && e.ok() && fast::timingOK(e,run,analog::FullTrigger(key)));
    assert(e.selection==key && e.channel==d.board.channel && e.rising==d.board.rising);
    assert(d.edge[0]>h.requested && d.edge[1]<h.released && d.masterOff>=d.masterOn);
    for (unsigned bug=0;bug<=6;++bug) receive(d,h,e,run,bug);
}

int main() {
    auto cal=tableFixture();
    AnalogBus bus;
    analog::Sweep sweep;
    analog::Qualify<AnalogBus,AnalogBus>(&bus,7,bus,sweep,&bus.available).run(&cal);
    assert(sweep.ok());
    for (unsigned m=0;m<=11;++m) trial(cal,sweep,m);
    for (unsigned i=2;i<=5;++i) trial(cal,sweep,0,i);
    for (unsigned key=1;key<=68;++key) if (key!=33) trial(cal,sweep,0,0,key);
    std::cout<<"Paired analog and digital handoff: "<<tests<<" offline cases passed\n";
}
