#include "joint_burst_bus.hpp"
#include "grid_front.hpp"
#include <cstdio>
#include <type_traits>
template<unsigned N> static void listen(const TrainSender<N> &a,const burst::TrainReport<N> &out,
        const quad::TrainEmitter<N> &left,unsigned scenario) {
    TrainListener<N> d(a,scenario);
    quad::TrainReceiver<N> receiver;
    quad::Listen<TrainListener<N>,TrainListener<N>,N> run(&d,7,d,&d.board.available,receiver,&d.armed,&d.page,&d.notice);
    run.run(d);
    const auto &e=receiver.state;
    const auto &r=e.control;
    if (e.ready!=(scenario==0))
        std::fprintf(stderr,"Listener %u ready %d stage %u error %u errorAt %x flags %x link %u visits %u polls %u seen %x master %llu elapsed %u\n",
            scenario,e.ready,e.stage,unsigned(r.error),r.errorAt,r.flags,unsigned(run.bus.fault),receiver.visits,r.polls,r.seen,
            (unsigned long long)d.masterAt,r.elapsed);
    assert(e.ready==(scenario==0) && !d.cmd && !d.board.txWrites && d.board.armed<=1 && !d.board.pulses);
    if (scenario) {
        if (scenario<19 || scenario>=22) assert(!d.grants && !d.masterAt);
        return;
    }
    assert(receiver.valid() && d.grants==1 && e.masterStart>=a.offAt && e.masterReleased<left.returned.confirmed &&
        e.masterReleased<left.masterOn && receiver.seen[0]<=left.armed.confirmed);
    quad::fast::CoupledTrain<N> index{};
    assert(index.template parse<true>(out.timing.events,5*N,out.edge.bounds,receiver.timing.events,4*N));
    if constexpr (N==4) {
        quad::fast::CoupledTrain<4> ordinary{};
        assert(ordinary.parse(out.timing.events,5*N,out.edge.bounds,receiver.timing.events,4*N)==!a.mixedTriplets);
    } else {
        // The stepped listener can span >16 revolutions. Refuse the
        // same long record through a normal digital capture parser.
        typename quad::fast::CoupledTrain<N>::Sink normal{};
        assert(!normal.parse(receiver.timing.events,4*N));
    }
    for (unsigned i=0;i<N;++i) for (unsigned j=i+1;j<N;++j) {
        auto diff=index.gap(i,j);
        assert(diff.valid() && diff.a==diff.b);
    }
}
int main(int argc,char **argv) {
    // --image replays only the checked numeric bytes on the simulated A card.
    const bool emit=argc==2 && !std::strcmp(argv[1],"--image");
    assert(emit || argc==1);
    auto cal=tableFixture();
    if (emit) {
        assert(std::fread(cal.image,1,sizeof cal.image,stdin)==sizeof cal.image);
        assert(std::getc(stdin)==EOF && !std::ferror(stdin));
        resealModel(cal);
    }
    TableBus bus;
    assert(bus.plan.resolve(cal,true,1000));
    analog::Sweep sweep;
    analog::Qualify<TableBus,TableBus>(&bus,7,bus,sweep,&bus.available).run(&cal,1000);
    assert(sweep.ok() && sweep.profile.key()==1000);
    // Only a canonical A request can arm the emitter. B has no local comparator.
    unsigned senders=0,listeners=0;
    for (uint64_t token=0;token<=65535;++token) {
        const quad::Request request{token};
        const auto high=token>>8;
        const bool valid=(token&255)==2 && high<=68 && high!=33;
        assert(request.accepts(true)==valid);
        assert(request.accepts(false)==(token==3));
        assert(request.key()==(valid ? high ? high:33:0));
        senders+=valid; listeners+=(token==3);
    }
    assert(senders==68 && listeners==1);
    for (unsigned bit=16;bit<64;++bit) for (uint64_t valid:{2u,3u,0x4402u}) {
        const quad::Request damaged{valid | (1ull<<bit)};
        assert(!damaged.accepts(true) && !damaged.accepts(false));
    }
    auto exercise=[&](auto count){
        constexpr unsigned N=decltype(count)::value;
        for (uint32_t key=1;key<=68;++key) {
            PXIeTomicEdgeChoice choice{};
            assert(pxieTomicEdgeChoice(key,&choice));
            TrainSender<N> d(choice.input);
            d.board.rising=choice.rising;
            for (unsigned j=0;j<2;++j) d.board.zeroCode[j]=sweep.profile.bias[j][analog::center];
            d.mixedTriplets=(key%2)==0;
            burst::TrainReport<N> out{};
            quad::Source<TrainSender<N>,TrainSender<N>,N> run(&d,7,d,&d.board.available,out);
            auto &r=run.reference;
            r.notice=d.gates+5;
            if constexpr (N>4) d.gates[5].waiting=quad::Profile<N>::value();
            r.armed.page=&d.ready;
            r.returned.page=&d.retired;
            r.expectedKey=key;
            run.run(&cal,&sweep,key,d);
            assert(r.sealed(out) && out.request()==key && !d.cmd && !d.board.pulses && !d.board.reg(trig::tx));
            assert(out.edge.channel==choice.input && out.edge.rising==choice.rising && out.requestedMV==choice.levelMV);
            assert(d.masters==1 && d.grants==1 && d.tx==3 && d.rx==2 && d.offAt>d.edge[N-1]);
            listen(d,out,r,0);
            std::vector<unsigned> thresholds,source,bias;
            for (const auto &op:d.board.serial) {
                if (op.first==0x06561701) thresholds.push_back(op.second);
                if (op.first==0x02520701) source.push_back(op.second);
                if (op.first==0x065a1701) bias.push_back(op.second);
            }
            assert((source==std::vector<unsigned>{0xa0,0xa0,0xa0,0xa1u+choice.input,0x80}));
            assert(thresholds.size()==4 && thresholds[2]==0x180000 && thresholds[3]==0x190000);
            if (emit) {
                std::printf("%u %u %u %d %u %u",key,unsigned(choice.input),unsigned(choice.rising),
                            int(choice.levelMV),thresholds[0],thresholds[1]);
                for (auto code:bias) std::printf(" %u",code);
                std::putchar('\n');
            }
            r.expectedKey=key==68 ? 1:key+1;
            assert(!r.sealed(out));
        }
        if (emit) return;
        std::printf("Joint trigger %u slots, 68 sender settings and listeners, 65536 tokens, 144 high-bit corruptions\n",N);
        for (unsigned m=0;m<(N>4 ? 16u:14u);++m) {
            TrainSender<N> d;
            d.mode=m;
            d.mixedTriplets=m==10;
            burst::TrainReport<N> out{};
            quad::Source<TrainSender<N>,TrainSender<N>,N> run(&d,7,d,&d.board.available,out);
            auto &r=run.reference;
            r.notice=d.gates+5;
            if constexpr (N>4) d.gates[5].waiting=quad::Profile<N>::value();
            r.armed.page=&d.ready;
            r.returned.page=&d.retired;
            run.run(&cal,&sweep,m==13?36:33,d); // 36 does not match the authorized key 33
            assert(!d.cmd && d.board.armed<=1 && !d.board.pulses && !d.board.reg(trig::tx));
            bool ok=r.sealed(out);
            if (ok!=(m==0 || m==10))
                std::fprintf(stderr,"Mode %u, stage %u, control %u, errorAt %x, issue %u, link %u, tx %u rx %u, observed %u, master %u, elapsed %u\n",
                    m,out.edge.stage,unsigned(out.edge.control.error),out.edge.control.errorAt,
                    unsigned(out.inspect().issue),unsigned(out.timing.bus.fault),d.tx,d.rx,out.taken,d.masters,out.edge.control.elapsed);
            assert(ok==(m==0 || m==10));
            if (ok) {
                for (unsigned scenario=0;scenario<22+N+unsigned(N>4)*2;++scenario) listen(d,out,r,scenario);
                assert(d.masters==1 && d.grants==1 && d.tx==3 && d.rx==2 && d.offAt>d.edge[N-1]);
                assert(r.startTicket<=r.armed.opened && r.armed.confirmed<=d.enabledAt && d.enabledAt<d.edge[0]);
                for (unsigned i=1;i<N;++i) assert(d.edge[i]-d.edge[i-1]>=150000);
            } else {
                assert(!d.masters && !d.grants && (!d.tx || d.tx==3));
            }
        }
        std::puts("Shared stepped emitter: both readbacks, malformed or missing tickets, missed slots, stale route and false reference rejected");
    };
    exercise(std::integral_constant<unsigned,4>{});
    if (!emit) {
        exercise(std::integral_constant<unsigned,8>{});
        exercise(std::integral_constant<unsigned,16>{});
    }
}
