#pragma once
#include <stdint.h>
#include "../../Shared/Headers/TopazAPI.h"
#include "TopazClock.hpp"

// The small FIFO used by tTopazFIFOCalibration and tTopazADCPhaseParityCalibration.
// No timestamps, DRAM, bus master, DMA, user-controlled addresses or scale factors.
namespace topaz::fifo {
inline constexpr uint32_t missing = 0xffffffff;
inline constexpr uint32_t statusReg = 0x20168, configReg = 0x2016c, sampleReg = 0x20170;
inline constexpr uint32_t config = (512u << 16) | (1u << 9) | (1u << 8) | 1u;
inline constexpr unsigned count = PXIeFifoSamples;
enum class Source : uint8_t { pattern, normal };
enum class Error : uint8_t {
    none, context, busy, decode, board, clock, stale, read, configMismatch,
    notArmed, noEdge, timeout, release, restore, pciRestore, incomplete
};

struct Record {
    Source source = Source::pattern;
    Error error = Error::none;
    uint16_t sequence = 0;
    bool pulsed = false, diagnostic = false;
    bool attempted = false, released = false, restored = false, pciRestored = false;
    uint32_t initial = missing, previous = missing, observed = missing;
    uint32_t armed = missing, done = missing, final = missing;
    uint32_t writes = 0, samples = 0, polls = 0, elapsed = 0;
    uint32_t offset = 0, last = missing, adc = missing, pll = missing;
    uint32_t raw[count]{};

    bool filled() const {
        return attempted && error == Error::none && released && restored && samples == count &&
               observed == config && armed != missing && done != missing &&
               (armed & 3) && (!pulsed || (source == Source::normal && (armed & 3) == 1)) &&
               (done & 2) && !(final & 3) && writes == (pulsed ? 5u : 4u);
    }
    bool ok() const { return filled() && pciRestored; }

    // EV10AQ190A TESTM=1, FlashM=00. Accept any phase and lane order but
    // require a single common excursion every eleven ticks on all four lanes.
    bool matchesPattern() const {
        if (!ok() || source != Source::pattern) return false;
        uint32_t base = missing, pulse = missing;
        for (unsigned lane = 0; lane < 4; ++lane) {
            uint32_t a = raw[lane] & 1023, b = raw[lane + 4] & 1023;
            uint32_t c = raw[lane + 8] & 1023;
            uint32_t idle = a == b ? a : c;
            if (base == missing) base = idle;
            if (idle != base) return false;
            unsigned hits = 0;
            for (unsigned i = lane; i < count; i += 4) {
                uint32_t code = raw[i] & 1023;
                if (i >= 44 && code != (raw[i-44] & 1023)) return false;
                if (code == idle) continue;
                if (pulse == missing) pulse = code;
                if (pulse != code) return false;
                if (i < 44) ++hits;
            }
            if (hits != 1) return false;
        }
        return base != pulse && pulse != missing;
    }
    // Group of the first flash on each lane, one byte per lane. Equal bytes
    // show that one transfer group holds the same instant on all lanes.
    uint32_t flashGroups() const {
        if (!matchesPattern()) return missing;
        uint32_t groups = 0;
        for (unsigned lane = 0; lane < 4; ++lane) {
            const uint32_t a = raw[lane] & 1023, b = raw[lane + 4] & 1023;
            const uint32_t idle = a == b ? a : raw[lane + 8] & 1023;
            unsigned at = 0;
            while (at < 11 && (raw[lane + 4 * at] & 1023) == idle) ++at;
            groups |= at << (8 * lane);
        }
        return groups;
    }

    void meta(uint64_t *out) const {
        static_assert(PXIeFifoScalars == 16 && count == 3 * 2 * PXIeFifoScalars);
        out[PXIeFifoResult] = uint64_t(error) | (uint64_t(source) << 8) |
                              (uint64_t(attempted) << 9) | (uint64_t(released) << 10) |
                              (uint64_t(restored) << 11) | (uint64_t(pciRestored) << 12) |
                              (uint64_t(pulsed) << 13) | (uint64_t(diagnostic) << 14) |
                              (uint64_t(sequence) << 16);
        out[PXIeFifoBefore] = initial;
        out[PXIeFifoConfig] = config;
        out[PXIeFifoPrevious] = previous;
        out[PXIeFifoObserved] = observed;
        out[PXIeFifoArmed] = armed;
        out[PXIeFifoDone] = done;
        out[PXIeFifoFinal] = final;
        out[PXIeFifoWrites] = writes;
        out[PXIeFifoCount] = samples;
        out[PXIeFifoPolls] = polls;
        out[PXIeFifoElapsedUS] = elapsed;
        out[PXIeFifoOffset] = offset;
        out[PXIeFifoLast] = last;
        out[PXIeFifoADC] = adc;
        out[PXIeFifoPLL] = pll;
    }
    bool block(uint32_t index, uint64_t *out, uint64_t requested = 0) const {
        if (requested != sequence || !ok() || index >= 3) return false;
        for (uint32_t i = 0; i < PXIeFifoScalars; ++i) {
            const unsigned first = 2 * (index * PXIeFifoScalars + i);
            out[i] = raw[first] | (uint64_t(raw[first + 1]) << 32);
        }
        return true;
    }
};

namespace detail {
constexpr uint32_t timeLimit = 250000, pollLimit = 8192;

template<class PCI, class Timer>
class Reader {
    PCI *pci;
    uint8_t bar;
    Timer &timer;
    Record &r;
    uint64_t start;
    bool connected = true;
    const uint32_t *online;
    bool present() {
        if (connected && online && !__atomic_load_n(online,__ATOMIC_ACQUIRE)) {
            connected=false;
            fail(Error::read);
        }
        return connected;
    }

    bool fail(Error e) {
        if (r.error == Error::none) r.error = e;
        return false;
    }
    bool active() {
        return (connected && timer.nowUS() - start < timeLimit) || fail(Error::timeout);
    }
    bool read(uint32_t reg, uint32_t &v, bool cleanup = false) {
        if (!present() || (!cleanup && !active())) return false;
        v = missing;
        pci->MemoryRead32(bar,reg,&v);
        r.offset = reg;
        r.last = v;
        if (!present() || v == missing) {
            connected = false;
            return fail(Error::read);
        }
        return cleanup || active();
    }
    void pulse(uint32_t value) {
        if (!present()) return;
        pci->MemoryWrite32(bar,statusReg,value);
        ++r.writes;
    }
    void set(uint32_t value) {
        if (!present()) return;
        pci->MemoryWrite32(bar,configReg,value);
        ++r.writes;
    }
    bool matches(uint32_t reg, uint32_t value) {
        uint32_t raw;
        return read(reg,raw) && (raw == value || fail(Error::board));
    }
    bool ready() {
        // The serial bus is separate. No serial access or analog switching here.
        if (!matches(0,0xc0107ad0) || !matches(0x10ac,0x76d01093) ||
            !matches(0x448,32) || !matches(0x20000,0x4f68696f) ||
            !matches(0x20010,0x728) || !matches(0x20e00,dma::expectedClock(timer,0)) ||
            !matches(0x20e04,0x10211) || !matches(0x20e08,0x80000440) ||
            !matches(0x21030,0xd3) || !read(0x20e14,r.pll) || !read(0x20100,r.adc))
            return false;
        // Same conditioning and PLL as the 041c/100-cycle session.
        if ((r.pll & 12) || (r.adc & 0x1001d) || (r.adc & 0x60) != 0x60)
            return fail(Error::clock);
        if (!read(statusReg,r.initial) || !read(configReg,r.previous)) return false;
        // Write back only a sane comparator field set. No status echo.
        if ((r.initial & 3) || (r.previous & ~0x03ff030fu)) return fail(Error::stale);
        return true;
    }
    bool wait(uint32_t mask, uint32_t &last, uint32_t us, Error reason) {
        const auto since = timer.nowUS();
        for (;;) {
            if (r.polls >= pollLimit || timer.nowUS() - since >= us) return fail(reason);
            ++r.polls;
            if (!read(statusReg,last)) return false;
            if (timer.nowUS() - since >= us) return fail(reason);
            if (last & mask) {
                if (!read(statusReg,last)) return false;
                return ((last & mask) && timer.nowUS() - since < us) || fail(reason);
            }
            timer.pause();
        }
    }
    void collect() {
        // The ADC pattern is already running. An edge may arrive between
        // the arm command and our first read. Accept DONE alone only after
        // observing idle, then independently confirm it before popping data.
        if (!wait(3,r.armed,50000,Error::notArmed)) return;
        // On v12 an arm without an edge gave 05, then pulse 4 and 1
        // left 06. Distinguish the trigger and acknowledge operations.
        // Hold off briefly for a natural edge. Issue pulse 4 only while
        // armed, then still require completion before draining any words.
        if (r.source == Source::normal && !(r.armed & 2)) {
            for (unsigned i = 0; i < 8; ++i) {
                timer.pause();
                uint32_t current;
                if (!read(statusReg,current)) return;
                if (current & 2) break;
                if (!(current & 1)) { fail(Error::notArmed); return; }
                if (i == 7) {
                    if (!active()) return;
                    pulse(4);
                    r.pulsed = true;
                }
            }
        }
        if (!wait(2,r.done,100000,Error::noEdge)) return;
        for (auto &word : r.raw) {
            if (!read(sampleReg,word)) return;
            ++r.samples;
        }
    }
    void release() {
        // k8827 uses 4,1 on timeout and 1 after draining a record.
        // No attempt to read after a timeout and no retrigger.
        if (!connected) return;
        if (!r.pulsed && (r.done == missing || !(r.done & 2))) pulse(4);
        pulse(1);
        for (unsigned i = 0; i < 128; ++i) {
            if (!read(statusReg,r.final,true)) return;
            if (!(r.final & 3)) { r.released = true; return; }
            timer.pause();
        }
        fail(Error::release);
    }
public:
    Reader(PCI *device, uint8_t barIndex, Timer &clock, Record &rec,const uint32_t *attached=nullptr)
        : pci(device), bar(barIndex), timer(clock), r(rec), start(timer.nowUS()), online(attached) {}
    // A timeout can precede a missing release read. Preserve the first
    // diagnostic while telling enclosing operations to cease BAR traffic.
    bool disconnected() const {return !connected;}
    void run() {
        if (!ready() || !active()) return;
        set(config);
        if (read(configReg,r.observed)) {
            if (r.observed != config) fail(Error::configMismatch);
            else if (active()) {
                pulse(2);
                collect();
                release();
            }
        }
        if (connected) {
            uint32_t now;
            set(r.previous);
            if (read(configReg,now,true)) {
                r.restored = now == r.previous;
                if (!r.restored) fail(Error::restore);
            }
        }
        auto duration = timer.nowUS() - start;
        if (duration >= timeLimit) fail(Error::timeout);
        if (!r.filled()) fail(Error::incomplete);
    }
};
} // namespace detail

// Each successful call invalidates the previous normal record. A failed
// transaction or a stale sequence can never be used to advance a session.
struct Session {
    Record current{};
    uint16_t next = 1;
    bool locked = false;
    bool begin(uint64_t requested) {
        if (locked || requested != next || next == 0 || next > PXIeFifoLimit) return false;
        locked = true;
        current = Record{};
        current.source = Source::normal;
        current.sequence = next++;
        return true;
    }
    void finish() {
        if (current.ok() && current.source == Source::normal && current.sequence != 0 &&
            current.sequence + 1 == next) locked = false;
    }
};

// The pattern can only be taken within the existing, qualified alignment.
// Normal mode requires a fresh PCI transaction and a successful prior pattern.
template<class PCI, class Timer>
void sample(PCI *pci, uint8_t bar, Timer &timer, Record &r, Source source, bool eligible) {
    if (r.attempted) return;
    r.attempted = true;
    r.source = source;
    if (!eligible || (source != Source::pattern && source != Source::normal)) {
        r.error = Error::context;
        return;
    }
    const auto start = timer.nowUS();
    const bool normal = source == Source::normal;
    uint16_t command = 0xffff;
    pci->ConfigurationRead16(4,&command);
    if (command != (normal ? 0 : 2)) { r.error = Error::busy; return; }
    if (normal) {
        pci->ConfigurationWrite16(4,2);
        pci->ConfigurationRead16(4,&command);
    }
    if (command != 2) r.error = Error::decode;
    else detail::Reader<PCI,Timer>(pci,bar,timer,r).run();
    if (normal) {
        pci->ConfigurationWrite16(4,0);
        pci->ConfigurationRead16(4,&command);
        r.pciRestored = command == 0;
        if (!r.pciRestored) r.error = Error::pciRestore;
    }
    const auto elapsed = timer.nowUS() - start;
    r.elapsed = elapsed > missing ? missing : uint32_t(elapsed);
}
} // namespace topaz::fifo
