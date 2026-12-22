#include "../Driver/Topaz/TopazFifo.hpp"
#include <cassert>
#include <cstdio>
#include <utility>
#include <vector>
using namespace topaz::fifo;
using Pair = std::pair<uint32_t,uint32_t>;

struct Bus {
    uint64_t time = 0;
    uint32_t reads = 0, badAt = 0, slowAt = 0, pos = 0, readyDelay = 0, edgeDelay = 0;
    uint32_t saved = 0, state = 0, adc = 0x8e0, pll = 0, signature = 0x4f68696f;
    uint16_t command = 0;
    bool gone = false, lostEnable = false, lostDisable = false, dropSetting = false;
    bool hold = false, dropRestore = false, freeze = false;
    bool forceWorks = true, forceDropsArm = true, ignorePulse = false;
    std::vector<Pair> writes;
    std::vector<uint16_t> cfg;
    uint64_t nowUS() { return time; }
    void pause() { if (!freeze) time += 100; }
    void ConfigurationRead16(unsigned reg, uint16_t *v) { assert(reg == 4); *v = command; }
    void ConfigurationWrite16(unsigned reg, uint16_t v) {
        assert(reg == 4 && (v == 2 || v == 0));
        cfg.push_back(v);
        if (!(v ? lostEnable : lostDisable)) command = v;
    }
    void MemoryRead32(unsigned bar, unsigned reg, uint32_t *v) {
        assert(bar == 3 && command == 2 && !gone);
        if (++reads == badAt) { *v = 0xffffffff; gone = true; return; }
        if (reads == slowAt) time += 500000;
        switch (reg) {
            case 0: *v = 0xc0107ad0; break;
            case 0x10ac: *v = 0x76d01093; break;
            case 0x448: *v = 32; break;
            case 0x20000: *v = signature; break;
            case 0x20010: *v = 0x728; break;
            case 0x20e00: *v = PXIeClockControl; break;
            case 0x20e04: *v = 0x10211; break;
            case 0x20e08: *v = 0x80000440; break;
            case 0x21030: *v = 0xd3; break;
            case 0x20e14: *v = pll; break;
            case 0x20100: *v = adc; break;
            case 0x2016c: *v = saved; break;
            case 0x20168:
                *v = 0x60202004 | state;
                if (state == 3 && readyDelay) { --readyDelay; *v &= ~3; }
                else if (state == 3 && edgeDelay) { --edgeDelay; *v &= ~2; }
                break;
            case 0x20170:
                assert((state & 2) && !readyDelay && !edgeDelay && pos < 96);
                *v = 0xabc00000 | (pos / 4 % 11 == pos % 4 ? 511 : 512);
                ++pos;
                break;
            default: assert(false);
        }
    }
    void MemoryWrite32(unsigned bar, unsigned reg, uint32_t v) {
        assert(bar == 3 && command == 2 && !gone && writes.size() < 5);
        writes.emplace_back(reg,v);
        if (reg == 0x2016c) {
            if (writes.size() == 1) { assert(v == 0x02000301); if (!dropSetting) saved = v; }
            else if (!dropRestore) saved = v;
        } else {
            assert(reg == 0x20168 && saved == 0x02000301);
            switch (v) {
                case 2: assert(state == 0 && writes.size() == 2); state = 3; break;
                case 4:
                    assert(state == 3 && writes.size() == 3);
                    if (forceWorks && !ignorePulse) {
                        readyDelay = edgeDelay = 0;
                        if (forceDropsArm) state = 2;
                    }
                    break;
                case 1: assert(state != 0); if (!hold) state = 0; break;
                default: assert(false);
            }
        }
    }
    Record run(Source mode = Source::normal, bool eligible = true) {
        Record r;
        sample(this,3,*this,r,mode,eligible);
        const auto before = reads;
        sample(this,3,*this,r,mode,eligible);
        assert(before == reads && r.attempted && r.writes == writes.size());
        assert(mode == Source::normal || cfg.empty());
        if (!cfg.empty()) assert((cfg == std::vector<uint16_t>{2,0}));
        return r;
    }
};

int main() {
    unsigned checked = 0;
    auto require = [&](bool ok) {
        if (!ok) std::fprintf(stderr,"FIFO assertion %u\n",checked+1);
        assert(ok); ++checked;
    };
    Bus good;
    good.saved = 0x1230105;
    auto r = good.run();
    require(r.ok() && good.pos == 96 && good.command == 0 && !r.matchesPattern());
    require(good.writes == std::vector<Pair>({{0x2016c,0x2000301},{0x20168,2},
                                            {0x20168,1},{0x2016c,0x1230105}}));
    uint64_t result[16]{};
    r.meta(result);
    require(result[PXIeFifoResult] == 0x1f00 && result[PXIeFifoCount] == 96 &&
            result[PXIeFifoBefore] == 0x60202004 && result[PXIeFifoWrites] == 4);
    require(!r.block(3,result) && !r.block(0xffffffff,result));
    for (unsigned i = 0; i < 3; ++i) {
        require(r.block(i,result));
        for (unsigned j = 0; j < 32; ++j)
            require(uint32_t(result[j/2] >> (32 * (j%2))) == r.raw[i*32+j]);
    }
    Bus diagnostic;
    diagnostic.command = 2;
    auto pattern = diagnostic.run(Source::pattern);
    require(!pattern.ok() && pattern.filled() && diagnostic.command == 2);
    pattern.pciRestored = true;
    require(pattern.matchesPattern());
    for (auto &sample : pattern.raw) {
        sample ^= 1;
        require(!pattern.matchesPattern());
        sample ^= 1;
    }
    for (unsigned phase = 0; phase < 11; ++phase) {
        for (unsigned i = 0; i < count; ++i) pattern.raw[i] = (i % 11 == phase) ? 682 : 0;
        require(pattern.matchesPattern());
    }
    for (auto &sample : pattern.raw) sample = 511;
    require(!pattern.matchesPattern());
    for (uint32_t i = 1; i <= good.reads; ++i) {
        Bus bad;
        bad.badAt = i;
        auto broken = bad.run();
        require(broken.error == Error::read && broken.pciRestored && !broken.block(0,result));
        Bus slow;
        slow.slowAt = i;
        auto late = slow.run();
        require(!late.ok() && late.pciRestored && slow.state == 0 && slow.saved == 0);
    }
    Bus late;
    late.readyDelay = 3; late.edgeDelay = 17; late.ignorePulse = true;
    require(late.run().ok() && late.time == 1800);
    Bus edge;
    edge.edgeDelay = 9;
    auto natural = edge.run();
    require(natural.ok() && !natural.pulsed && natural.writes == 4 && natural.armed == 0x60202005);
    for (bool drop : {false, true}) {
        Bus forced;
        forced.forceDropsArm = drop;
        forced.edgeDelay = 10000;
        const auto f = forced.run();
        require(f.ok() && f.pulsed && f.writes == 5 && f.samples == count);
        require(f.initial == 0x60202004 && f.armed == 0x60202005 &&
                f.done == (drop ? 0x60202006u : 0x60202007u) && f.final == f.initial);
        require(forced.writes == std::vector<Pair>({{0x2016c,config},{0x20168,2},{0x20168,4},
                                                    {0x20168,1},{0x2016c,0}}));
        for (uint32_t i = 1; i <= forced.reads; ++i) {
            Bus lost;
            lost.edgeDelay = 10000; lost.badAt = i;
            const auto bad = lost.run();
            require(bad.error == Error::read && bad.pciRestored && !bad.ok());
            Bus slow;
            slow.edgeDelay = 10000; slow.slowAt = i;
            const auto timed = slow.run();
            require(!timed.ok() && timed.pciRestored && !slow.state && !slow.saved);
        }
    }
    Bus unarmed;
    unarmed.readyDelay = 9999;
    auto no = unarmed.run();
    require(no.error == Error::notArmed && no.samples == 0 && no.released && no.restored);
    Bus trigger;
    trigger.edgeDelay = 9999; trigger.forceWorks = false;
    no = trigger.run();
    require(no.error == Error::noEdge && no.samples == 0 && no.released && no.restored);
    require(trigger.writes == std::vector<Pair>({{0x2016c,config},{0x20168,2},{0x20168,4},
                                               {0x20168,1},{0x2016c,0}}));
    Bus frozen;
    frozen.freeze = true;
    frozen.edgeDelay = 99999; frozen.forceWorks = false;
    no = frozen.run();
    require(no.error == Error::noEdge && no.polls == 8192 && no.released && no.restored);
    Session session;
    for (unsigned sequence = 1; sequence <= PXIeFifoLimit; ++sequence) {
        require(!session.begin(sequence - 1u) && !session.begin(UINT64_MAX) && !session.begin(sequence+1u));
        require(session.begin(sequence) && !session.begin(sequence));
        auto &part = session.current;
        require(!part.attempted && !part.block(0,result,sequence - 1));
        Bus capture;
        capture.edgeDelay = sequence % 2 ? 9999 : 0;
        sample(&capture,3,capture,part,Source::normal,true);
        require(part.ok() && part.sequence == sequence && part.pulsed == bool(sequence % 2));
        session.finish();
        require(!session.locked);
        part.meta(result);
        require(result[PXIeFifoResult] == ((sequence << 16) | (part.pulsed ? 0x3f00 : 0x1f00)));
        for (unsigned i = 0; i < 3; ++i) {
            require(part.block(i,result,sequence) && !part.block(i,result,sequence-1) &&
                    !part.block(i,result,sequence+1) && !part.block(i,result,UINT64_MAX));
        }
    }
    require(!session.begin(65) && session.current.sequence == 64);
    Session fault;
    Bus broken;
    broken.hold = true;
    require(fault.begin(1));
    sample(&broken,3,broken,fault.current,Source::normal,true);
    fault.finish();
    require(fault.locked && !fault.begin(2) && !fault.current.block(0,result,1));
    Session unopened;
    require(unopened.begin(1));
    unopened.finish();
    require(unopened.locked && !unopened.begin(2));
    Bus stuck;
    stuck.hold = true;
    require(stuck.run().error == Error::release && stuck.saved == 0);
    Bus wrong;
    wrong.dropSetting = true;
    require(wrong.run().error == Error::configMismatch && wrong.writes.size() == 2);
    Bus lost;
    lost.dropRestore = true;
    require(lost.run().error == Error::restore && lost.command == 0);
    for (auto v : {1u,2u,3u}) {
        Bus stale;
        stale.state = v;
        require(stale.run().error == Error::stale && stale.writes.empty());
    }
    Bus prior;
    prior.saved = 0x400;
    require(prior.run().error == Error::stale && prior.writes.empty());
    Bus clock;
    clock.pll = 8;
    require(clock.run().error == Error::clock && clock.writes.empty());
    for (unsigned v : {1,4,8,16,32,64,65536}) {
        Bus bad;
        bad.adc ^= v;
        require(bad.run().error == Error::clock && bad.writes.empty());
    }
    Bus empty;
    require(empty.run(Source::normal,false).error == Error::context && !empty.reads && empty.cfg.empty());
    Bus illegal;
    illegal.command = 6;
    require(illegal.run().error == Error::busy && illegal.cfg.empty());
    Bus decode;
    decode.lostEnable = true;
    require(decode.run().error == Error::decode && decode.writes.empty());
    Bus restore;
    restore.lostDisable = true;
    require(restore.run().error == Error::pciRestore);
    Bus wrongBoard;
    wrongBoard.signature ^= 1;
    require(wrongBoard.run().error == Error::board && wrongBoard.writes.empty());
    std::printf("FIFO: %u checks, 96 word pattern, pulse, sequence and no-edge cleanup on virtual bus\n",checked);
}
