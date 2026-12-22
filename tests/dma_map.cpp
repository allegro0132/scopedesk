#include "../Driver/DMA/DMAMap.hpp"
#include <cassert>
#include <cstdio>
#include <cstring>
#include <vector>
using namespace topaz::dma;

struct Virtual {
    uint8_t data[4][page]{};
    uint16_t cmd = 0;
    uint64_t time = 0;
    std::vector<unsigned> config, reads, prepared, completed;
    unsigned disconnect = 0, wrong = 0, late = 0, fail = 0, step = 0, badList = 0;
    unsigned badPayload = 0, overlap = 0, noDirection = 0, shortMap = 0;
    bool enableFailed = false, restoreFailed = false, split = false, low = false;
    uint64_t nowUS() { return time; }
    void ConfigurationRead16(unsigned offset, uint16_t *out) {
        assert(offset == 4);
        *out = cmd;
    }
    void ConfigurationWrite16(unsigned offset, uint16_t val) {
        assert(offset == 4 && val == (config.empty() ? 2 : 0) && config.size() < 2);
        if (!(val ? enableFailed : restoreFailed)) cmd = val;
        config.push_back(val);
    }
    // There is deliberately no MemoryWrite method in this test.
    void MemoryRead32(unsigned bar, unsigned off, uint32_t *out) {
        assert(bar == 1 && cmd == 2 && reads.size() < 42 && !step);
        reads.push_back(off);
        time += 5;
        switch (off) {
            case 0: *out = 0xc0107ad0; break;
            case 0x10ac: *out = 0x76d01093; break;
            case 0xc: *out = 0x50489030; break;
            case 0x10: *out = 0x02090004; break;
            case 0x1c: *out = 0x2000; break;
            case 0x100: *out = 0x20091; break;
            case 0x448: *out = 0x20; break;
            case 0x20000: *out = 0x4f68696f; break;
            case 0x20010: *out = 0x728; break;
            case 0x20e00: *out = PXIeClockControl; break;
            case 0x20e04: *out = 0x10211; break;
            case 0x20e08: *out = 0x80000440; break;
            case 0x21030: *out = 0xd3; break;
            case 0x20e14: *out = 0; break;
            case 0x20100: *out = 0x8e0; break;
            case 0xa4: *out = 0x480; break;
            case 0x2154: case 0x2254: case 0x2160: case 0x2260:
            case 0x24800: case 0x26800: case 0x21060: case 0x2103c:
            case 0x2108c: case 0x21070: *out = off; break;
            default:
                assert(off >= 0x2058 && off <= 0x2f58 && (off & 255) == 0x58);
                *out = off == 0x2658 ? 1 : 2;
        }
        if (late == reads.size()) time += 500000;
        if (disconnect == reads.size()) *out = UINT32_MAX;
        if (wrong == reads.size()) *out ^= 1;
    }
    uint32_t allocate(unsigned i, bool list, Mapping &m) {
        assert(cmd == 0 && i < 4 && list == (i%2) && reads.size() == 42);
        if (++step == fail) return 0x1234;
        m.bytes = data[i];
        return 0;
    }
    uint32_t prepare(unsigned i, Mapping &m) {
        assert(!cmd && m.bytes == data[i] && !m.prepared);
        if (++step == fail) return 0x1235;
        prepared.push_back(i);
        m.flags = noDirection == i + 1 ? 0 : (i % 2 ? 2 : 1);
        m.prepared = true;
        m.count = split && !(i%2) ? 4 : 1;
        uint64_t base = low ? 0x10000 : 0x123450000ULL;
        uint64_t addr = base + 0x100000 * (overlap == i + 1 ? 0 : i);
        for (unsigned j = 0; j < m.count; ++j)
            m.parts[j] = {addr + j * 0x8000,page / m.count};
        if (shortMap == i + 1) m.parts[0].bytes -= 128;
        if (i%2) {
            assert(m.bytes[7] == 0x80 && !m.bytes[8] && !m.bytes[15]);
            assert(m.bytes[17] == (split ? 16 : 64));
        }
        return 0;
    }
    uint32_t complete(unsigned i) {
        assert(!cmd && prepared[prepared.size()-completed.size()-1] == i);
        completed.push_back(i);
        if (badPayload == i+1 || badList == i+1) data[i][page-1] ^= 1;
        return ++step == fail ? 0x1236 : 0;
    }
    Report run(bool valid = true) {
        Report r;
        survey(this,1,*this,*this,r,valid);
        assert(!r.finished && config.empty());
        assert(r.begin());
        survey(this,1,*this,*this,r,valid);
        auto steps = step, count = unsigned(reads.size());
        assert(r.finished && !r.begin() && prepared.size() == completed.size());
        survey(this,1,*this,*this,r,valid);
        assert(step == steps && reads.size() == count);
        assert(config.empty() || (config.size() == 2 && (cmd == 0 || restoreFailed)));
        return r;
    }
};

int main() {
    unsigned n = 0;
    for (int low = 0; low <= 1; ++low) for (int split = 0; split <= 1; ++split) {
        Virtual t;
        t.low = low; t.split = split;
        auto r = t.run();
        assert(r.ok() && r.elapsed == 210 && r.lastOffset == 0x21070 && r.reads == 42);
        assert(r.active == 64 && r.stopped == 0xffbf && r.mask64 == (low ? 0u : 15u));
        assert(r.flags == 0x99 && r.linkBytes[0] == (split ? 80u : 32u));
        assert(r.segments[1] == (split ? 4u : 1u));
        uint64_t v[PXIeMapScalars]{};
        r.meta(v);
        assert(v[PXIeMapReady] == 7 && v[PXIeMapState] == pair(4,4));
        assert(v[PXIeMapAccess] == pair(0x21070,0x21070) && v[PXIeMapStreams] == pair(0x24800,0x26800));
        ++n;
    }
    for (unsigned i = 1; i <= 42; ++i) {
        Virtual t;
        t.disconnect = i;
        auto r = t.run();
        assert(!r.ok() && r.restored && r.reads == i && r.error == Error::disconnected && !t.step);
        Virtual l;
        l.late = i;
        assert(l.run().error == Error::timeout && !l.step);
        n += 2;
        if (i > 15) continue;
        Virtual w;
        w.wrong = i;
        assert(w.run().error == Error::identity && !w.step);
        ++n;
    }
    for (unsigned i = 1; i <= 12; ++i) {
        Virtual t;
        t.fail = i;
        auto r = t.run();
        assert(!r.ok() && r.restored && r.code && !r.integrity);
        assert(r.error == (i > 8 ? Error::complete : (i%2 ? Error::allocate : Error::prepare)));
        ++n;
    }
    for (unsigned i = 1; i <= 4; ++i) {
        Virtual t;
        t.shortMap = i;
        assert(t.run().error == Error::segments);
        Virtual d;
        d.noDirection = i;
        assert(d.run().error == Error::direction);
        Virtual c;
        (i%2 ? c.badPayload : c.badList) = i;
        assert(c.run().error == Error::corrupt);
        n += 3;
        if (i > 1) {
            Virtual o;
            o.overlap = i;
            assert(o.run().error == Error::overlap);
            ++n;
        }
    }
    Virtual bad,cmd,en,restore;
    assert(bad.run(false).error == Error::context && bad.config.empty());
    cmd.cmd = 4;
    assert(cmd.run().error == Error::command && cmd.config.empty());
    en.enableFailed = true;
    assert(en.run().error == Error::decode && en.reads.empty());
    restore.restoreFailed = true;
    assert(restore.run().error == Error::restore && !restore.step);
    n += 4;
    Mapping m{};
    m.bytes = cmd.data[0];
    m.count = 2;
    m.parts[0] = {0x10000,8192};
    m.parts[1] = {0x12000,8192};
    assert(m.valid(false) && !m.valid(true));
    for (uint64_t a : {uint64_t(0),uint64_t(0x10100),uint64_t(0x12001),UINT64_MAX-127}) {
        m.parts[1].address = a;
        assert(!m.valid(false));
        ++n;
    }
    std::printf("DriverKit mapping: %u virtual scenarios, 42 fixed reads, no BAR writes or bus mastering\n",n);
}
