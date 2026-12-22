#pragma once
#include "../Driver/Topaz/TopazSurvey.hpp"
#include <array>
#include <cassert>
#include <cstdio>
#include <map>
#include <vector>
using namespace topaz::inventory;
#include "capability_fixture.hpp"

struct Port {
    uint16_t command = 0;
    uint32_t badRead = 0xfffffffe;
    unsigned reads = 0, failWrite = 0;
    bool badDecode = false, badRestore = false;
    uint64_t time = 0, interval = 1;
    uint64_t nowUS() { time += interval; return time; }
    uint32_t base = 0x5000;
    Fixture fixture;
    std::map<uint32_t, uint32_t> regs = {
        {0, 0xc0107ad0}, {0x10ac, 0x76d01093}, {0xc, 0x50489030}, {0x10, 0x02090004},
        {0x1c, 0x2000}, {0x448, 0x20}, {0x20000, 0x4f68696f},
        {0xc0, base | 0x8c}, {0xe0, 0}, {0x100, 0x20091}, {0x584, 0x80100808},
        {0x58c, 0x30006}, {0x20010, 0x4000}, {0x20100, 5}, {0x20e08, 0}, {0x20e14, 0}};
    std::vector<uint32_t> writes;
    void ConfigurationRead16(unsigned pos, uint16_t *v) {
        assert(pos == 4);
        *v = command;
    }
    void ConfigurationWrite16(unsigned pos, uint16_t v) {
        assert(pos == 4 && (v == 2 || v == 0));
        if (v == 2 ? !badDecode : !badRestore) command = v;
    }
    void MemoryRead32(unsigned bar, uint32_t pos, uint32_t *v) {
        assert(bar == 1 && command == 2 && regs.count(pos));
        *v = pos == badRead ? 0xffffffff : regs.at(pos);
    }
    void MemoryWrite32(unsigned bar, uint32_t pos, uint32_t v) {
        assert(bar == 1 && command == 2 && pos == 0xe0 && (v == 0 || v == 0x1000));
        writes.push_back(pos);
        if (writes.size() != failWrite) regs.at(pos) = v;
    }
    void MemoryRead8(unsigned bar, uint32_t pos, uint8_t *v) {
        assert(bar == 1 && command == 2 && pos >= base && pos < base + 4096);
        assert(regs.at(0x58c) == 0x30006 && regs.at(0x584) == 0x80100808);
        assert(++reads <= 216);
        if (!fixture.readByte(pos - base + regs.at(0xe0), *v)) *v = 0xff;
    }
    Survey run() { return survey(this, 1, *this); }
};
