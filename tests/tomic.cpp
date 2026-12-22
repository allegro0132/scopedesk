#include "../Driver/Tomic/TomicStart.hpp"
#include <cassert>
#include <cstdio>
#include <fstream>
#include <map>
#include <utility>
#include <vector>

using namespace topaz::tomic;
using Word = std::pair<uint32_t,uint32_t>;
static std::vector<Word> trace;

static topaz::inventory::Survey sample() {
    topaz::inventory::Survey s;
    s.restoredPCI = true;
    s.status = 32;
    s.ohio = 0x4f68696f;
    s.options = 0x728;
    s.adc = 0x10805;
    s.clock = 0x800004c0;
    s.pll = 13;
    s.caps.table.crc = 0x625f;
    s.caps.reads = 148;
    s.caps.nodes = 4;
    s.caps.error = topaz::inventory::Error::none;
    constexpr uint16_t data[][2] = {
        {0x1,1}, {0x100,257}, {0x101,1}, {0x104,0}, {0x105,4626}, {0x106,1024},
        {0x107,1024}, {0x108,450}, {0x109,12287}, {0x10a,507}, {0x10e,112}, {0x10f,100}
    };
    auto &t = s.caps.table;
    for (auto &x : data) {
        int i = t.index(x[0]);
        t.present |= 1u << i;
        t.fields[i] = x[1];
    }
    return s;
}

struct Bus {
    uint64_t time = 0;
    uint32_t reads = 0, polls = 0, serialReads = 0, ack = 0, ready = 0, flush = 0;
    uint32_t badAt = 0, tooSlowAt = 0, stalledSerial = 0, glitch = 0, sleepFault = 0;
    uint32_t delaySerial = 0, delayAck = 0, delayMemory = 0;
    uint32_t serialBusy = 0, serialPending = 0, resets = 0;
    uint16_t cmd = 0;
    unsigned clockReads=0, clockMismatch=0;
    bool invalid = false, shortSleep = false, failEnable = false, failRestore = false;
    bool stuckHigh = false, stuckLow = false, memoryNever = false, frozen = false;
    std::map<uint32_t,uint32_t> regs{
        {0,0xc0107ad0},{0x10ac,0x76d01093},{0xc,0x50489030},{0x10,0x02090004},
        {0x1c,0x2000},{0x448,32},{0x20000,0x4f68696f},{0x20010,0x728},
        {0x20e58,1},{0x20e00,0xfc},{0x20e04,0x14},{0x20e08,0x800004c0},
        {0x20e14,13},{0x20100,0x10805},{0x2000c,0},{0x21030,0}
    };
    std::vector<Word> writes;
    std::vector<unsigned> config, sleeps;
    uint64_t nowUS() { return time; }
    void pause() { if (!frozen) time += 100; ++polls; }
    void delayUS(unsigned us) {
        sleeps.push_back(us);
        if (sleeps.size() == sleepFault) time += shortSleep ? us - 1 : 5000000;
        else time += us;
    }
    void ConfigurationRead16(unsigned reg, uint16_t *v) {
        assert(reg == 4);
        *v = cmd;
    }
    void ConfigurationWrite16(unsigned reg, uint16_t v) {
        assert(reg == 4 && (v == 0 || v == 2));
        config.push_back(v);
        if (!(v ? failEnable : failRestore)) cmd = v;
    }
    void MemoryRead32(unsigned bar, uint32_t off, uint32_t *out) {
        assert(cmd == 2 && bar == 3 && !invalid && regs.count(off));
        ++reads;
        if (reads == badAt) { invalid = true; *out = 0xffffffff; return; }
        if (reads == tooSlowAt) time += 6000000;
        auto v = regs.at(off);
        if (off==0x20e00 && ++clockReads==clockMismatch) v^=0x1000;
        if (off == 0x20e58) {
            ++serialReads;
            if (serialReads == delaySerial) time += 50000;
            if (serialPending) { --serialPending; v = 0; }
            if (stalledSerial && serialReads >= stalledSerial) v = 0;
        }
        if (off == 0x20e14) {
            ++ack;
            if (ack == delayAck) time += 1000000;
            if (ack == glitch) v ^= 4;
        }
        if (off == 0x2000c) { assert(flush < 2 && resets == flush + 1); ++flush; }
        if (off == 0x21030) {
            assert(flush == 2);
            ++ready;
            if (ready == delayMemory) time += 2000000;
            if (memoryNever) v = 1;
            else if (ready == glitch) v = 2;
        }
        *out = v;
    }
    void MemoryWrite32(unsigned bar, uint32_t off, uint32_t value) {
        assert(cmd == 2 && bar == 3 && !invalid && off >= 0x20000 && off < 0x40000);
        assert(writes.size() < trace.size() && trace[writes.size()] == Word(off,value));
        writes.emplace_back(off,value);
        if (off == 0x20e54) serialPending = serialBusy;
        if (off == 0x20e00 || off == 0x20e04) regs[off] = value;
        if (off == 0x20e14) {
            assert(value == 1 || value == 2);
            regs[off] = ((value == 1 || stuckHigh) && !stuckLow) ? 13 : 1;
        }
        if (off == 0x21088) {
            assert(resets == flush && value == ++resets);
            if (value == 2) regs[0x21030] = 3;
        }
    }
    Report run(bool eligible = true) {
        auto t = start(this,3,*this,eligible);
        if (config.empty()) assert(writes.empty() && !reads);
        else assert((config == std::vector<unsigned>{2,0}));
        assert(cmd == 0 || failRestore || config.empty());
        assert(t.writes == writes.size() && t.frames <= 27);
        return t;
    }
};

int main() {
    std::ifstream file("tests/tomic-writes.txt");
    uint32_t a, b;
    while (file >> std::hex >> a >> b) trace.emplace_back(a,b);
    assert(file.eof() && trace.size() == 75);
    if constexpr (PXIeSharedClock) trace.insert(trace.begin()+4,Word(0x20e00,0x10df));
    unsigned count = 0;
    auto check = [&](bool ok) {
        if (!ok) std::fprintf(stderr,"Tomic assertion %u failed\n",count + 1);
        assert(ok);
        ++count;
    };
    auto fixture = sample();
    check(matches(fixture));
    for (unsigned i = 0; i < topaz::inventory::tagCount; ++i) {
        auto bad = fixture;
        if (!(bad.caps.table.present & (1u << i))) continue;
        bad.caps.table.fields[i] ^= 1;
        check(!matches(bad));
        bad.caps.table.present &= ~(1u << i);
        check(!matches(bad));
    }
    for (unsigned i = 0; i < 9; ++i) {
        auto bad = fixture;
        switch (i) {
            case 0: bad.restoredPCI = false; break;
            case 1: bad.restoredSPI = false; break;
            case 2: ++bad.options; break;
            case 3: ++bad.caps.nodes; break;
            case 4: ++bad.caps.reads; break;
            case 5: ++bad.caps.table.crc; break;
            case 6: bad.adc ^= 1; break;
            case 7: bad.clock ^= 1; break;
            default: bad.pll ^= 1;
        }
        Bus t;
        check(t.run(matches(bad)).error == Failure::incompatible && t.config.empty());
    }
    Bus good;
    const auto done = good.run();
    check(done.succeeded() && done.writes == expectedWrites && done.frames == 27 && done.memory == 3);
    check(done.asserted == 13 && done.released == 1 && done.adc == 0x10805);
    check(good.serialReads == 54 && good.ready == 5 && good.ack == 6 && good.flush == 2);
    check(good.sleeps == std::vector<unsigned>({1000,42650,1000,42650,1000,42650,500}));
    check(done.elapsed == 131450 && done.polls == 58 && done.control == PXIeClockControl && done.routing == 0x10211);
    uint64_t out[PXIeTomicCount]{};
    done.encode(Step::start,out);
    check(out[0] == 0x1000e && out[1] == expectedWrites && out[2] == 27 &&
          out[PXIeTomicControlOrID] == PXIeClockControl && out[PXIeTomicRoutingOrDeskew] == 0x10211);
    if constexpr (PXIeSharedClock) {
        check(good.clockReads==3 && done.control==0x10df);
        for (auto j : {1u,2u,3u}) {
            Bus t;
            t.clockMismatch=j;
            const auto value=t.run();
            check(!value.succeeded() && value.error==Failure::inconsistent && value.restored &&
                  t.writes.size()==(j<3 ? 3+j : expectedWrites));
        }
    }
    for (auto n : {1u,2u}) {
        Bus serialDelay;
        serialDelay.delaySerial = n;
        check(serialDelay.run().error == Failure::serial && serialDelay.writes.size() == (n - 1) * 2);
        Bus ackDelay;
        ackDelay.delayAck = n + 1;
        check(ackDelay.run().error == Failure::reset && ackDelay.writes.size() == 13+PXIeSharedClock);
        Bus memDelay;
        memDelay.delayMemory = n;
        check(memDelay.run().error == Failure::memory && memDelay.writes.back() == Word(0x21088,2));
    }
    Bus invalid;
    check(perform(&invalid,3,invalid,true,Step(2)).error == Failure::incompatible && invalid.config.empty());
    Bus slow;
    slow.serialBusy = 7;
    check(slow.run().succeeded() && slow.polls == 189);
    for (unsigned i = 1; i <= good.reads; ++i) {
        Bus lost;
        lost.badAt = i;
        const auto t = lost.run();
        check(!t.succeeded() && t.error != Failure::none && t.restored);
        Bus delayed;
        delayed.tooSlowAt = i;
        const auto late = delayed.run();
        check(!late.succeeded() && late.restored);
    }
    for (unsigned i = 1; i <= 54; ++i) {
        Bus busy;
        busy.stalledSerial = i;
        const auto t = busy.run();
        check(t.error == Failure::serial && t.restored && t.frames == (i - 1) / 2);
    }
    for (auto item : {0u,0x10acu,0xcu,0x10u,0x1cu,0x448u,0x20000u,0x20010u,0x20100u,0x20e08u,0x20e14u}) {
        Bus t;
        ++t.regs.at(item);
        check(!t.run().succeeded() && t.writes.empty());
    }
    for (auto initial : {1u,2u,4u,6u,0xffffu}) {
        Bus t;
        t.cmd = initial;
        check(t.run().error == Failure::busy && t.config.empty() && t.cmd == initial);
    }
    for (unsigned i = 1; i <= 7; ++i) for (bool shortSleep : {true,false}) {
        Bus t;
        t.sleepFault = i;
        t.shortSleep = shortSleep;
        check(t.run().error == Failure::timeout && t.writes.size() < expectedWrites);
    }
    Bus failed;
    failed.failEnable = true;
    check(failed.run().error == Failure::decode && failed.writes.empty());
    Bus failedClose;
    failedClose.failRestore = true;
    check(failedClose.run().error == Failure::restore);
    Bus assertReset;
    assertReset.stuckLow = true;
    check(assertReset.run().error == Failure::reset && assertReset.writes.size() == 13+PXIeSharedClock);
    Bus releaseReset;
    releaseReset.stuckHigh = true;
    check(releaseReset.run().error == Failure::reset && releaseReset.writes.size() == 14+PXIeSharedClock);
    Bus ackChanged;
    ackChanged.glitch = 3;
    check(ackChanged.run().error == Failure::reset && ackChanged.writes.size() == 13+PXIeSharedClock);
    Bus memory;
    memory.memoryNever = true;
    check(memory.run().error == Failure::memory && memory.writes.back() == Word(0x21088,2));
    // An active low alias must never allow the first frame to be sent.
    Bus alias;
    alias.regs[0x1058] = 1;
    alias.regs[0x20e58] = 0;
    const auto failedAlias = alias.run();
    check(failedAlias.error == Failure::serial && failedAlias.offset == 0x20e58 &&
          failedAlias.restored && alias.writes.empty() && failedAlias.frames == 0);
    Bus frozen;
    frozen.frozen = true;
    frozen.regs[0x20e58] = 0;
    check(frozen.run().error == Failure::serial && frozen.polls == 200000 && frozen.writes.empty());
    std::printf("Tomic 76d0 startup: %u checks, %u reads, %u fixed writes on virtual bus\n",
                count,good.reads,expectedWrites);
}
