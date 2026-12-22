#include "edge_bus.hpp"
using EdgeCheck=analog::Detect<InputBus,InputBus>;
int main(int argc,char **argv) {
    auto cal=tableFixture();
    AnalogBus b;
    analog::Sweep sweep;
    analog::Qualify<AnalogBus,AnalogBus>(&b,7,b,sweep,&b.available).run(&cal);
    assert(sweep.ok());
    auto run=[&](InputBus &bus,bool pass) {
        analog::Edge out;
        EdgeCheck detect(&bus,7,bus,out,&bus.available);
        detect.run(&cal,&sweep,!bus.rising);
        if (pass && !out.ok()) fprintf(stderr,"error %u at %x value %x stage %u writes %u commands %u flags %x, done %llu\n",
            unsigned(out.control.error),out.control.errorAt,out.control.errorValue,out.stage,out.serialWrites,out.commands,
            out.control.flags,(unsigned long long)out.control.afterRecords);
        assert(out.ok()==pass && out.control.finished && !bus.cmd && !bus.pulses && bus.armed<=1);
        const auto prior=bus.access;
        detect.run(&cal,&sweep,!bus.rising);
        assert(bus.access==prior);
        if (!pass) assert(out.control.error!=rec::Error::none);
        return out;
    };
    std::ofstream file;
    if (argc==2) file.open(argv[1],std::ios::binary);
    unsigned faults=0;
    for (bool second:{false,true}) {
        InputBus q(second);
        auto e=run(q,true);
        assert(q.steps==7 && q.commands==52 && q.thresholdCount==4 && q.records==2 && q.sourceCommands==5);
        assert(q.reg(trig::rx)==0x4000 && !q.reg(trig::mux) && q.reg(0x20e00)==0x10df);
        assert(q.selected==1 && q.armed==1 && q.adc==2);
        assert(q.serial[13].second==0x180000+(e.profile.high[e.channel]<<4));
        assert(q.serial[14].second==0x190000+(e.profile.low[e.channel]<<4));
        if (argc==2) {
            uint64_t words[16+PXIeEdgeTraceWords]{};
            e.meta(words,second?0x1c9:0x1c8);
            e.trace(words+16);
            file.write(reinterpret_cast<char *>(words),sizeof words);
            assert(file.good());
        }
        for (unsigned k=2;k<=5;++k) {
            InputBus bad(second);
            bad.reverseFault=k;
            const auto stopped=run(bad,false);
            assert(bad.steps==k+1 && stopped.taken==k+4 && stopped.stage==7 &&
                   stopped.point[k+3].done==2 && stopped.returned);
            ++faults;
        }
        for (unsigned k=1;k<=16;++k) {
            InputBus bad(second);
            bad.fault=k;
            run(bad,k==16);
            ++faults;
        }
        for (unsigned k=1;k<=q.access;++k) {
            InputBus bad(second);
            bad.lostAt=k;
            run(bad,false);
            ++faults;
        }
        for (unsigned k=1;k<=q.ready;++k) {
            InputBus bad(second);
            bad.blocked=k;
            run(bad,false);
            ++faults;
        }
    }
    printf("Analog edge: both polarities and sources, 0/0/0/1/1/1/1/1/1/2, no software edge, %u injected cases passed\n",faults);
}
