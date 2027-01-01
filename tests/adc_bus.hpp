#pragma once
#include "../Driver/Tomic/TomicStart.hpp"
#include <cassert>
#include <cstdio>
#include <utility>
#include <vector>

using namespace topaz::tomic;
using Word = std::pair<uint32_t,uint32_t>;

struct ADCBus {
    unsigned cmd = 0, reads = 0, bad = 0, ids = 0, pulse = 0, stuck = 0;
    unsigned id = 0x41c, id2 = 0, lockReads = 0, loseLock = 0, errorFlags = 0;
    unsigned mem = 3, route = 0x10211, adc = 0x10805, adcFlags = 0x60, cycles = 0;
    unsigned fifoConfig = 0, fifoState = 0, fifoCount = 0;
    bool fifoEarly = false, fifoNoEdge = false;
    bool afterFault = false, blocked = false, shutdown = false, reset = false;
    bool shortWait = false, noClock = false, noRestore = false;
    unsigned mode = PXIeADCMode;
    // Groups 1, 12 and 23 flash on all four lanes, as on both real cards.
    bool sameGroup = false;
    uint64_t time = 0;
    std::vector<Word> log;
    uint64_t nowUS() { return time; }
    void delayUS(uint32_t t) { time += t - shortWait; }
    void pause() { time += 2000; }
    void ConfigurationRead16(unsigned i, uint16_t *v) { assert(i == 4); *v = cmd; }
    void ConfigurationWrite16(unsigned i, uint16_t v) {
        assert(i == 4 && (v == 0 || v == 2));
        if (v || !noRestore) cmd = v;
    }
    void MemoryRead32(unsigned bar, unsigned reg, uint32_t *out) {
        assert(!afterFault && bar == 2 && cmd == 2);
        if (++reads == bad) { afterFault = true; *out = 0xffffffff; return; }
        switch (reg) {
            case 0: *out = pxie::chipID; break;
            case 0x10ac: *out = pxie::twoChannel; break;
            case 0xc: *out = 0x50489030; break;
            case 0x10: *out = 0x02090004; break;
            case 0x1c: *out = 0x2000; break;
            case 0x448: *out = 32; break;
            case 0x20000: *out = 0x4f68696f; break;
            case 0x20010: *out = 0x728; break;
            case 0x21030: *out = mem; break;
            case 0x20e00: *out = PXIeClockControl; break;
            case 0x20e04: *out = route; break;
            case 0x20e08: *out = noClock ? 0x4c0 : 0x80000440; break;
            case 0x20168: *out = fifoState; break;
            case 0x2016c: *out = fifoConfig; break;
            case 0x20170:
                assert(!shutdown && (fifoState & 2) && fifoCount < 96 && fifoConfig == 0x02000301);
                if (sameGroup) *out = (fifoCount/4)%11 == 1 ? 1023 : 0;
                else *out = fifoCount % 11 ? 0 : 1023;
                ++fifoCount;
                break;
            case 0x20e14:
                ++lockReads;
                *out = reset ? 13 : (loseLock == lockReads || lockReads == 1 ? 9 : 1);
                break;
            case 0x20e58: *out = !blocked; break;
            case 0x20e5c:
                assert(log.back() == Word(0x20e54,0x2031710));
                ++ids;
                *out = 0xff000000 | (ids == 2 && id2 ? id2 : id);
                break;
            case 0x20100: *out = adc | (shutdown ? errorFlags : 0); break;
            case 0x20108: *out = 0x1f8203; break;
            default: assert(false);
        }
    }
    void MemoryWrite32(unsigned bar, unsigned reg, uint32_t value) {
        assert(bar == 2 && cmd == 2 && !afterFault);
        log.emplace_back(reg,value);
        switch (reg) {
            case 0x20e14: assert(value == 4); break;
            case 0x2016c: assert(!shutdown); fifoConfig = value; break;
            case 0x20168:
                assert(!shutdown && cycles == 101 && fifoConfig == 0x02000301);
                fifoState = value == 2 ? (fifoEarly ? 2 : fifoNoEdge ? 1 : 3) : 0;
                break;
            case 0x20100:
                if (value == 1 || value == 2) {
                    assert(++pulse <= 2003);
                    if (value == 1) ++cycles;
                    if (stuck == pulse) adc = 0x10804;
                    else adc = value == 1 ? 0x10805 : 0x10800 | adcFlags;
                } else if (value == 0x10000) adc &= ~0x10000;
                else assert(value == 0x80 || value == 0x100);
                break;
            case 0x20e5c: if (value == (0x810180|mode)) shutdown = true; break;
            case 0x20e54: case 0x20104: case 0x20134: case 0x20e28: break;
            default: assert(false);
        }
    }
    topaz::tomic::Report run(bool eligible = true) {
        auto r = perform(this,2,*this,eligible,Step::align);
        assert((noRestore || !cmd) && r.writes == log.size() && !r.succeeded());
        return r;
    }
};
