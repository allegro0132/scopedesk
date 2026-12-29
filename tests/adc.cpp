#include "adc_bus.hpp"
using Device=ADCBus;

static std::vector<Word> expected(unsigned cycles, bool held) {
    std::vector<Word> v{{0x20e14,4}};
    if (held) v.emplace_back(0x20100,2);
    // Additional ID guard before entering the vendor's test-pattern path.
    auto id = [&] { v.insert(v.end(),{{0x20e5c,0},{0x20e54,0x2020f10},{0x20e54,0x2031710}}); };
    id();
    if constexpr (PXIeADCMode==4) v.insert(v.end(),{{0x20e5c,0x810104},{0x20e54,0x2021710}});
    v.insert(v.end(),{{0x20e5c,0x850001},{0x20e54,0x2021710},
                      {0x20e5c,(0x811180|PXIeADCMode)},{0x20e54,0x2021710}});
    id();
    for (unsigned i = 0; i < cycles; ++i) {
        v.emplace_back(0x20100,1);
        v.emplace_back(0x20100,2);
    }
    v.insert(v.end(),{{0x20100,1},{0x20104,0x28040028},{0x20134,0x6801e848},
                      {0x20100,2},{0x20100,0x80},{0x20100,0x100},{0x20100,0x10000},
                      {0x20e28,1},{0x20e28,0x101}});
    if constexpr (PXIeADCMode==4) v.insert(v.end(),{{0x20e5c,0x811184},{0x20e54,0x2021710}});
    v.insert(v.end(),{{0x20e5c,(0x810180|PXIeADCMode)},{0x20e54,0x2021710}});
    return v;
}

int main() {
    unsigned count = 0;
    auto check = [&](bool b) {
        if (!b) std::fprintf(stderr,"ADC assertion %u failed\n",count + 1);
        assert(b);
        ++count;
    };
    for (auto id : {0x0418u,0x041cu}) for (bool held : {false,true}) {
        Device d;
        d.id = id;
        if (!held) d.adc = 0x10800;
        auto r = d.run();
        auto n = id == 0x418 ? 1000 : 100;
        check(r.aligned() && r.cycles == unsigned(n) && d.ids == 2 && d.shutdown);
        check(d.log == expected(n,held) && d.cycles == unsigned(n + 1));
        check(r.id == id && r.deskew == 0x1f8203 && r.elapsed == 701500);
        uint64_t out[PXIeTomicCount]{};
        r.encode(Step::align,out);
        check(out[0] == 0x30016 && out[PXIeTomicControlOrID] == id &&
              out[PXIeTomicRoutingOrDeskew] == 0x1f8203 &&
              out[PXIeTomicSerialCycles] == ((uint64_t(n) << 32) | 1));
        if (!held) continue;
        for (unsigned i = 1; i <= d.reads; ++i) {
            Device lost;
            lost.id = id;
            lost.bad = i;
            auto result = lost.run();
            check(!result.aligned() && result.restored && result.error == Failure::badRead);
        }
    }
    for (auto id : {0u,1u,8u,0x4188u,0x410u,0x41fu,0xffffu}) {
        Device d;
        d.id = id;
        check(d.run().error == Failure::unknownADC && d.ids == 1 && d.pulse == 1);
    }
    Device changed;
    changed.id2 = 0x418;
    check(changed.run().error == Failure::unknownADC && changed.ids == 2 && changed.pulse == 1);
    for (auto i : {1u,2u,40u,201u,202u,203u}) {
        Device d;
        d.stuck = i;
        check(d.run().error == Failure::adcHandshake && d.pulse == i && !d.shutdown);
    }
    for (unsigned flags : {0u,0x20u,0x40u}) {
        Device d;
        d.adcFlags = flags;
        check(d.run().error == Failure::deskew && !d.shutdown);
    }
    for (unsigned flags : {8u,16u,0x10000u}) {
        Device d;
        d.errorFlags = flags;
        check(d.run().error == Failure::flags && d.shutdown);
    }
    for (auto i : {2u,3u,4u}) {
        Device d;
        d.loseLock = i;
        auto r = d.run();
        check(r.error == (i == 4 ? Failure::flags : Failure::unlock));
        if (i < 4) check(d.log.size() == 1);
    }
    for (unsigned test = 0; test < 4; ++test) {
        Device d;
        d.mem = 0xd3;
        d.adcFlags = 0xe0;
        d.fifoEarly = test == 1;
        d.fifoNoEdge = test == 2;
        if (test == 3) d.id = 0x418;
        topaz::fifo::Record pattern;
        const auto result = perform(&d,2,d,true,Step::align,&pattern);
        check(result.aligned() && d.shutdown && d.fifoConfig == 0 && d.fifoState == 0 && !d.cmd);
        check(pattern.samples == (test <= 1 ? 96 : 0) && pattern.pciRestored);
        check(pattern.matchesPattern() == (test <= 1) && result.writes + pattern.writes == d.log.size());
        check(d.log[d.log.size()-2] == Word(0x20e5c,(0x810180|PXIeADCMode)));
        if (test == 2) check(pattern.error == topaz::fifo::Error::noEdge && pattern.released);
        if (test == 3) check(pattern.error == topaz::fifo::Error::context && pattern.writes == 0);
    }
    Device unsupported;
    check(unsupported.run(false).error == Failure::incompatible && !unsupported.reads);
    Device route;
    route.route = 0x214;
    check(route.run().error == Failure::initialState && route.log.empty());
    Device reset;
    reset.reset = true;
    check(reset.run().error == Failure::reset && reset.log.empty());
    Device clock;
    clock.noClock = true;
    check(clock.run().error == Failure::adcNotReady && clock.log.size() == 1);
    Device blocked;
    blocked.blocked = true;
    check(blocked.run().error == Failure::serial && !blocked.ids);
    Device fast;
    fast.shortWait = true;
    check(fast.run().error == Failure::timeout && !fast.ids);
    Device memory;
    memory.mem = 1;
    check(memory.run().error == Failure::initialState && memory.log.empty());
    Device noRestore;
    noRestore.noRestore = true;
    auto r = noRestore.run();
    check(!r.aligned() && !r.restored && r.error == Failure::restore);
    std::printf("ADC alignment: %u checks, virtual 0x0418/0x041c\n",count);
}
