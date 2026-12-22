#include "../Driver/Topaz/TopazResponse.hpp"
#include <cassert>
#include <cstdio>
#include <fstream>
#include <tuple>
#include <vector>
using namespace topaz::response;
using Event = std::tuple<char,unsigned,unsigned>;
static std::vector<Event> events;
struct Rig {
    uint64_t time = 0;
    unsigned reads = 0, writes = 0, serialReads = 0, stalled = 0, badAt = 0, slowAt = 0;
    unsigned wrongAt = 0, shortSleep = 0, sleeps = 0, pos = 0, config = 0, status = 0;
    unsigned arms = 0, event = 0, done = 0, clipped = 0, drift = 0, stuck = 0, noEdge = 0;
    bool disconnected = false, lostEnable = false, lostRestore = false, natural = false;
    uint16_t command = 0;
    uint64_t nowUS() { return time; }
    void pause() { time += 10; }
    void delayUS(unsigned us) {
        assert(us == 30000);
        trace('T',us,2);
        time += ++sleeps == shortSleep ? 29999 : us;
    }
    void trace(char kind, unsigned a, unsigned value) {
        assert(event < events.size() && events[event] == Event(kind,a,value));
        ++event;
    }
    void ConfigurationRead16(unsigned reg, uint16_t *v) { assert(reg == 4); *v = command; }
    void ConfigurationWrite16(unsigned reg, uint16_t v) {
        assert(reg == 4 && (v == 0 || v == 2));
        if (!(v ? lostEnable : lostRestore)) command = v;
    }
    void MemoryRead32(unsigned bar, unsigned reg, uint32_t *v) {
        assert(bar == 1 && command == 2 && !disconnected);
        if (++reads == badAt) { *v = 0xffffffff; disconnected = true; return; }
        if (reads == slowAt) time += 2200000;
        switch (reg) {
            case 0: *v = 0xc0107ad0; break;
            case 0x10ac: *v = 0x76d01093; break;
            case 0x448: *v = 32; break;
            case 0x20000: *v = 0x4f68696f; break;
            case 0x20010: *v = 0x728; break;
            case 0x20e00: *v = PXIeClockControl; break;
            case 0x20e04: *v = 0x10211; break;
            case 0x20e08: *v = 0x80000440; break;
            case 0x21030: *v = 0xd3; break;
            case 0x20e14: *v = 0; break;
            case 0x20100: *v = 0x8e0; break;
            case 0x20e58:
                if (stalled && ++serialReads >= stalled) { *v = 0; return; }
                *v = 1; trace('R',reg,1); break;
            case 0x2016c: *v = config; break;
            case 0x20168: *v = 0x60202004 | status; break;
            case 0x20170: {
                assert((status & 2) && config == 0x2000301 && pos < 96);
                auto k = pos % 4;
                unsigned code = 480 + k * 4;
                if (arms == clipped) code = 0;
                if (arms == drift && k == 1) code += 7;
                if ((arms == 2 && k == 1) || (arms == 5 && k == 3)) code += 40;
                if ((arms == 3 && k == 1) || (arms == 6 && k == 3)) code -= 40;
                ++pos;
                *v = code ^ 512;
                break;
            }
            default: assert(false);
        }
        if (reads == wrongAt) *v ^= 1;
    }
    void MemoryWrite32(unsigned bar, unsigned reg, uint32_t value) {
        assert(!disconnected && command == 2 && bar == 1 && ++writes <= 91);
        switch (reg) {
            case 0x20e5c: case 0x20e60: case 0x20e54: trace('W',reg,value); break;
            case 0x2016c: assert(value == (config == 0 ? 0x2000301 : 0)); config = value; break;
            case 0x20168:
                assert(config == 0x2000301);
                if (value == 2) {
                    assert(!status && ++arms <= 7);
                    pos = 0;
                    status = natural ? 3 : 1;
                } else if (value == 4) {
                    assert(status);
                    if (noEdge != arms) status |= 2;
                } else {
                    assert(value == 1 && status);
                    if (arms != stuck) status = 0;
                    if (pos == 96) ++done;
                }
                break;
            default: assert(false);
        }
    }
    Report run(bool eligible = true) {
        Report report;
        assert(report.begin());
        measure(this,1,*this,report,eligible);
        const auto before = writes;
        assert(!report.begin());
        measure(this,1,*this,report,eligible);
        assert(before == writes);
        return report;
    }
};

int main() {
    unsigned checked = 0;
    auto require = [&](bool ok) {
        if (!ok) std::fprintf(stderr,"response expectation %u\n",checked + 1);
        assert(ok); ++checked;
    };
    std::ifstream trace("tests/offset-response.txt");
    char kind;
    unsigned a,v;
    while (trace >> kind >> std::hex >> a >> v) events.emplace_back(kind,a,v);
    require(events.size() == 112);
    Rig good;
    auto r = good.run();
    uint64_t result[16]{};
    r.meta(result);
    require(r.ok() && r.polls == 48 && good.event == events.size() && good.time >= 240000 &&
            good.done == 7 && good.command == 0 && good.writes == 91);
    require(result[PXIeResponseWrites] == 56 && result[PXIeResponseSerial] == 24 &&
            result[PXIeResponseValid] == 7 && result[PXIeResponseFifoWrites] == 35 &&
            result[PXIeResponseFifoWords] == 672 && !result[PXIeResponseFailure]);
    require(!r.get(0) && !r.get(8) && !r.get(UINT64_MAX));
    for (unsigned i = 1; i <= 7; ++i) {
        auto f = r.get(i);
        require(f && f->sequence == i && f->ok() && f->diagnostic);
        f->meta(result);
        require(result[PXIeFifoResult] == ((i << 16) | 0x7f00));
        for (unsigned block = 0; block < 3; ++block)
            require(f->block(block,result,i) && !f->block(block,result,i + 1));
    }
    Rig edge;
    edge.natural = true;
    require(edge.run().ok() && edge.writes == 84);
    for (unsigned i = 1; i <= good.reads; ++i) {
        Rig bad;
        bad.badAt = i;
        auto t = bad.run();
        require(!t.ok() && !t.present && t.restored && bad.disconnected &&
                !t.get(1) && !bad.command && t.error == Error::lost);
        Rig slow;
        slow.slowAt = i;
        t = slow.run();
        require(!t.ok() && !t.get(1) && t.restored && !slow.command);
    }
    for (unsigned i = 1; i <= 48; ++i) {
        Rig stalled;
        stalled.stalled = i;
        auto t = stalled.run();
        require(!t.ok() && t.error == Error::serial && t.restored && !t.get(1));
    }
    for (unsigned i = 1; i <= 13; ++i) {
        Rig bad;
        bad.wrongAt = i;
        require(bad.run().error == Error::identity && !bad.writes);
    }
    for (unsigned i = 1; i <= 8; ++i) {
        Rig early;
        early.shortSleep = i;
        require(early.run().error == Error::timeout && !early.command);
    }
    for (unsigned i = 1; i <= 7; ++i) {
        Rig clip;
        clip.clipped = i;
        auto t = clip.run();
        require(t.error == Error::clipping && !t.get(1) && t.atMiddle && clip.arms == i);
        Rig stuck;
        stuck.stuck = i;
        t = stuck.run();
        require(t.error == Error::fifoFault && t.atMiddle && stuck.arms == i);
        Rig timeout;
        timeout.noEdge = i;
        t = timeout.run();
        require(t.error == Error::fifoFault && t.atMiddle && timeout.arms == i && t.restored);
    }
    Rig baseline;
    baseline.drift = 4;
    require(baseline.run().error == Error::baseline && baseline.arms == 4);
    Rig forbidden;
    require(forbidden.run(false).error == Error::context && forbidden.reads == 0);
    Rig busy;
    busy.command = 6;
    require(busy.run().error == Error::busy && !busy.writes);
    Rig noEnable;
    noEnable.lostEnable = true;
    require(noEnable.run().error == Error::decode && !noEnable.writes);
    Rig restore;
    restore.lostRestore = true;
    require(restore.run().error == Error::pciRestore);
    std::printf("Offset response: %u checks, %u reads, 112 serial events and 7 records on virtual bus\n",
                checked,good.reads);
}
