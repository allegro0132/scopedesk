#include "burst_order.hpp"
static unsigned accesses=0,links=0,trials=0,invalid=0;

template<unsigned N> static void trial(const AnalogCal &cal,const analog::Sweep &sweep,bool second,
                  unsigned problem=0,unsigned logic=0,unsigned scenario=0,unsigned reverse=0,
                  unsigned loss=0,unsigned link=0,unsigned key=0) {
    ++trials;
    if (!key) key=second?36:33;
    PXIeTomicEdgeChoice choice{};
    assert(pxieTomicEdgeChoice(key,&choice) && choice.input==unsigned(second));
    StepsBus<N> d(second);
    d.board.rising=choice.rising;
    d.problem=problem;d.board.fault=logic;d.scenario=scenario;d.board.reverseFault=reverse;
    d.board.lostAt=loss;
    d.gone=link;
    auto session=std::make_unique<burst::TrainSession<N>>();
    unsigned released=0;
    auto acquire=[&] {
        return session->acquire(&d,7,d,&d.board.available,&cal,&sweep,key,d,
            [&](auto *p,const auto &){assert(p==&d && !d.cmd);++released;});
    };
    bool ok=acquire();
    const unsigned ops=d.board.access+d.board.writes+d.io+d.writes;
    assert(!acquire() && released==1 && !d.cmd && ops==d.board.access+d.board.writes+d.io+d.writes);
    assert(!d.board.pulses && d.board.armed<=1 && d.grants<=1 && d.masters<=1 && !session->complete());
    bool expected=!problem && !logic && !scenario && !reverse && !loss && !link;
    const auto &o=session->outcome();
    const auto &e=o.edge;
    const auto &r=e.control;
    if (ok!=expected) fprintf(stderr,"second %d fault %u logic %u scenario %u reverse %u ok %d stage %u ctrl %u at %x v %x ops %u/%u sw %u/%u/%u sa %u count %u outputs %u bus %u cb %u/%u, success %x, state %u, flags %x, seen %x, time %u\n",
          second,problem,logic,scenario,reverse,ok,e.stage,unsigned(r.error),r.errorAt,r.errorValue,r.reads,r.writes,e.serialWrites,e.commands,e.waitUS,o.serialAtArm,o.taken,o.outputs,unsigned(o.timing.bus.fault),d.board.steps,d.board.records,r.flags,r.state,o.timing.bus.flags,r.seen,r.elapsed);
    assert(ok==expected);
    uint64_t report[burst::TrainReport<N>::wordCount]{};
    assert(o.encode(report,456)==expected);
    if (ok) {
        assert(o.chronology() && o.motion() && o.ok() && session->ready() && !session->complete());
        using Issue=typename burst::TrainReport<N>::Issue;
        using Problem=typename fast::Segmented<N,true>::Problem;
        using Plan=fast::Record::PlanIssue;
        assert(o.rejected.issue==Issue::none && o.inspect().issue==Issue::none);
        static bool tested=false;
        if (!tested) {testOrders<N>(o);tested=true;}
        auto damaged=o;
        auto reject=[&](auto change, Issue expected) {
            damaged=o;
            change(damaged);
            auto reason=damaged.inspect();
            assert(reason.issue==expected && !damaged.ok() && !damaged.encode(report,456));
            ++invalid;
            return reason;
        };
        assert(e.selection==key && e.channel==choice.input && e.rising==choice.rising);
        PXIeTomicPlan plan{};
        assert(pxieTomicEdgePlanForRange(cal.image,sizeof cal.image,key,20,1000,&plan));
        assert(e.profile.low[e.channel]==plan.lowDAC && e.profile.high[e.channel]==plan.highDAC);
        reject([](auto &x){x.edge.channel^=1;},Issue::selection);
        reject([](auto &x){x.edge.rising=!x.edge.rising;},Issue::selection);
        reject([](auto &x){x.edge.selection=69;},Issue::selection);
        reject([](auto &x){x.requestedMV^=1;},Issue::selection);
        reject([](auto &x){x.edge.selection+=x.requestedMV>0 ? -4:4;},Issue::selection);
        reject([](auto &x){++x.edge.commands;},Issue::serial);
        reject([](auto &x){x.edge.control.elapsed=burst::Limits<N>::totalUS+1;},Issue::duration);
        reject([](auto &x){x.edge.control.readyPolls=1;},Issue::polls);
        reject([](auto &x){x.timing.events[7]^=1;},Issue::eventData);
        reject([](auto &x){x.timing.hostEndUS=x.timing.hostBeginUS;},Issue::hostInterval);
        const auto tdc=reject([](auto &x){x.timing.events[13]+=4096*128;},Issue::index);
        assert(tdc.index==2 && tdc.record.kind==Problem::plan && tdc.record.plan==Plan::tdc &&
               tdc.record.phaseLead==131 && !tdc.record.phaseLag);
        const auto stop=reject([](auto &x){x.timing.events[5*N-1]+=128;},Issue::index);
        assert(stop.index==N-1 && stop.record.kind==Problem::plan && stop.record.plan==Plan::trail &&
               stop.record.tail==170130 && stop.record.ticks==12ull*ComparatorBus::wrap-8);
        const auto latch=reject([](auto &x){x.at[2].raw=940000000;},Issue::latch);
        assert(latch.index==2 && latch.measured==940000000 && latch.threshold==3ull*burst::Layout::span-512);
        // A remembered rejection remains terminal even if another copy of
        // the report is subsequently repaired.
        damaged=o;
        damaged.rejected=latch;
        assert(!damaged.ok() && !damaged.encode(report,456));
        accesses=d.board.access;
        links=d.io;
        assert(d.masters==1 && d.grants==1 && d.board.armed==1 && d.confirm==2);
        assert(!o.encode(nullptr,456) && !o.encode(report,0));
        auto check=[&](auto damage) {
            auto copy=o;
            damage(copy);
            assert(!copy.ok() && !copy.encode(report,456));
            ++invalid;
        };
        for (unsigned i=0;i<burst::Limits<N>::observations;++i) {
            check([=](auto &x){++x.at[i].status;});
            check([=](auto &x){++x.at[i].state;});
            check([=](auto &x){++x.at[i].done;});
            check([=](auto &x){++x.at[i].raw;});
            check([=](auto &x){x.at[i].us=burst::Limits<N>::armUS;});
            if (i) check([=](auto &x){x.at[i].us=x.at[i-1].us;});
        }
        check([](auto &x){++x.serialAtArm;});
        check([](auto &x){++x.edge.commands;});
        check([](auto &x){--x.edge.serialWrites;});
        check([](auto &x){++x.edge.waitUS;});
        check([](auto &x){x.edge.after.input=2;});
        check([](auto &x){x.edge.active.input=0;});
        check([](auto &x){x.edge.before.input=0;});
        check([](auto &x){--x.taken;});
        check([](auto &x){++x.outputs;});
        check([](auto &x){x.edge.control.emitted=1;});
        check([](auto &x){x.timing.bus.masterUS=50000;});
        check([](auto &x){x.timing.bus.elapsed=x.edge.control.elapsed+1;});
        check([](auto &x){x.timing.bus.elapsed=x.doneUS-1;});
        check([](auto &x){x.timing.hostEndUS=x.timing.hostBeginUS+burst::Limits<N>::setupUS;});
        check([](auto &x){x.timing.hostEndUS=x.timing.hostBeginUS-1;});
        check([](auto &x){x.edge.control.readyPolls=1;});
        check([](auto &x){x.edge.profile.loadMask=1;});
        check([](auto &x){x.edge.profile.acMask=2;});
    } else {
        if (problem==2 || problem==10 || problem==11 || problem==15) {
            using Issue=typename burst::TrainReport<N>::Issue;
            assert(o.rejected.issue==(problem==2 ? Issue::latch:Issue::index));
            if (problem==15) assert(o.rejected.record.plan==fast::Record::PlanIssue::turns);
            assert(r.error==analog::Error::count && e.stage==10 && d.masters==1 && d.grants==1);
        }
        assert(!session->ready());
        auto frame=std::make_unique<fast::Frame>();
        assert(!session->next(0,*frame,[](auto t,unsigned,unsigned,bool){assert(false);return t;}));
    }
}

template<unsigned N> static void suite() {
    accesses=links=trials=invalid=0;
    auto cal=tableFixture();
    AnalogBus bus;
    analog::Sweep sweep;
    analog::Qualify<AnalogBus,AnalogBus>(&bus,7,bus,sweep,&bus.available).run(&cal);
    assert(sweep.ok());
    burst::TrainReport<N> pre;
    assert(!pre.configure(nullptr,&sweep,33) && !pre.configure(&cal,nullptr,36));
    for (unsigned k=0;k<=256;++k) {
        assert(burst::approved(k)==(k>=1 && k<=68));
        if (burst::approved(k)) trial<N>(cal,sweep,(k-1)&1,0,0,0,0,0,0,k);
        else assert(!pre.configure(&cal,&sweep,k));
    }
    auto bad=sweep;
    ++bad.profile.bias[1][analog::center];
    assert(!pre.configure(&cal,&bad,33));
    bad=sweep;
    bad.profile.rangeMV=2000;
    assert(!pre.configure(&cal,&bad,36));
    for (bool second:{false,true}) {
        trial<N>(cal,sweep,second);
        for(unsigned p=1;p<=15;++p) trial<N>(cal,sweep,second,p);
        for(unsigned p:{1,2,3,4,5,6,7,9,10,11,12,13,15}) trial<N>(cal,sweep,second,0,p);
        for(unsigned p=1;p<=6;++p) trial<N>(cal,sweep,second,0,0,p);
        for(unsigned s=2;s<5*N-3;++s) if ((s-1)%5) trial<N>(cal,sweep,second,0,0,0,s);
        for(unsigned i=1;i<=accesses;++i) trial<N>(cal,sweep,second,0,0,0,0,i);
        for(unsigned i=1;i<=links;++i) trial<N>(cal,sweep,second,0,0,0,0,0,i);
    }
    std::printf("Comparator %u-slot self-test: 68 choices plus 2 defaults, %u individual fault or disconnect cases, %u receipt mutations rejected\n",N,trials-70,invalid);
}
int main() {
    suite<4>();
    suite<8>();
    suite<16>();
}
