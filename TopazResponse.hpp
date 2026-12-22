#pragma once
#include "TopazFifo.hpp"

// Bounded self-test of the two input offset DACs. These are diagnostic
// counts, never volts. No caller-provided channel, register, code or length.
namespace topaz::response {
constexpr unsigned count = PXIeResponseFrames;
constexpr uint32_t middle = 0x8000, high = 0x8200, low = 0x7e00;
struct Step { uint32_t channel, dac; };
inline constexpr Step plan[count] = {
    {2,middle}, {0,high}, {0,low}, {2,middle}, {1,high}, {1,low}, {2,middle}
};
enum class Error : uint8_t {
    none, context, busy, decode, identity, lost, serial, timeout, fifoFault,
    baseline, pciRestore, incomplete, clipping
};

struct Report {
    bool attempted = false, atMiddle = false, restored = false, present = true;
    Error error = Error::none;
    uint32_t frame = 0, valid = 0, writes = 0, serial = 0, polls = 0, elapsed = 0;
    uint32_t serialStatus = fifo::missing, offset = 0, last = fifo::missing;
    uint32_t fifoWrites = 0, words = 0;
    fifo::Record data[count]{};
    bool begin() {
        if (attempted) return false;
        attempted = true;
        error = Error::context;
        return true;
    }
    bool ok() const {
        return attempted && error == Error::none && atMiddle && restored && present &&
               frame == count && valid == count && writes == 56 && serial == 24 &&
               words == 96 * count && fifoWrites >= 4 * count && fifoWrites <= 5 * count;
    }
    const fifo::Record *get(uint64_t index) const {
        if (!ok() || index == 0 || index > count || !data[index-1].ok()) return nullptr;
        return &data[index-1];
    }
    void meta(uint64_t *out) const {
        static_assert(PXIeResponseScalars == 16);
        out[PXIeResponseFailure] = uint32_t(error);
        out[PXIeResponseFrame] = frame;
        out[PXIeResponseValid] = valid;
        out[PXIeResponseWrites] = writes;
        out[PXIeResponseSerial] = serial;
        out[PXIeResponsePolls] = polls;
        out[PXIeResponseElapsed] = elapsed;
        out[PXIeResponseBaseline] = atMiddle;
        out[PXIeResponseRestored] = restored;
        out[PXIeResponsePresent] = present;
        out[PXIeResponseSerialStatus] = serialStatus;
        out[PXIeResponseOffset] = offset;
        out[PXIeResponseLastValue] = last;
        out[PXIeResponseFifoError] = frame && frame <= count ? uint32_t(data[frame-1].error) : 0;
        out[PXIeResponseFifoWrites] = fifoWrites;
        out[PXIeResponseFifoWords] = words;
    }
};

namespace detail {
constexpr uint64_t deadline = 2000000;
template<class PCI, class Timer>
class Sweep {
    PCI *pci;
    uint8_t bar;
    Timer &timer;
    Report &r;
    uint64_t start;
    bool fail(Error error) {
        if (r.error == Error::none) r.error = error;
        return false;
    }
    bool active() {
        return r.present && (timer.nowUS() - start < deadline || fail(Error::timeout));
    }
    bool read(uint32_t reg, uint32_t &v) {
        if (!active()) return false;
        v = fifo::missing;
        pci->MemoryRead32(bar,reg,&v);
        r.last = v;
        r.offset = reg;
        if (v == fifo::missing) { r.present = false; return fail(Error::lost); }
        return active();
    }
    bool is(uint32_t reg, uint32_t expected) {
        uint32_t x;
        return read(reg,x) && (x == expected || fail(Error::identity));
    }
    bool check() {
        return is(0,0xc0107ad0) && is(0x10ac,0x76d01093) && is(0x448,32) &&
               is(0x20000,0x4f68696f) && is(0x20010,0x728) &&
               is(0x20e00,PXIeClockControl) && is(0x20e04,0x10211) && is(0x20e08,0x80000440) &&
               is(0x21030,0xd3) && is(0x20e14,0) && is(0x20100,0x8e0);
    }
    bool idle() {
        return is(fifo::statusReg,0x60202004) && is(fifo::configReg,0);
    }
    bool ready() {
        const auto begin = timer.nowUS();
        while (r.polls < 50000 && timer.nowUS() - begin < 50000) {
            ++r.polls;
            if (!read(0x20e58,r.serialStatus)) return false;
            if (timer.nowUS() - begin >= 50000) break;
            if (r.serialStatus & 1) return true;
            timer.pause();
        }
        return fail(Error::serial);
    }
    bool write(uint32_t address, uint32_t value) {
        if (!active() || r.writes >= 56) return fail(Error::incomplete);
        pci->MemoryWrite32(bar,address,value);
        ++r.writes;
        return true;
    }
    bool send(uint32_t command, uint32_t value, bool wide = false) {
        if (r.serial >= 24 || !ready()) return false;
        if (wide && !write(0x20e60,4)) return false;
        if (!write(0x20e5c,value) || !write(0x20e54,command) || !ready()) return false;
        ++r.serial;
        return true;
    }
    bool program(unsigned channel, uint32_t code) {
        if (channel > 1 || (code != middle && code != high && code != low))
            return fail(Error::context);
        r.atMiddle = false;
        // Replay the channel's unchanged 37-bit conditioning word and latch.
        if (!send(0x065a1701,0x180000 + (channel << 16) + code) ||
            !send(0x0f422410 + (channel << 18),0x111fd6dd,true) || !send(0x025e0701,0)) return false;
        const auto begin = timer.nowUS();
        timer.delayUS(30000);
        if (!active() || timer.nowUS() - begin < 30000) return fail(Error::timeout);
        r.atMiddle = code == middle;
        return true;
    }
    bool collect(unsigned index) {
        auto &record = r.data[index];
        record.attempted = true;
        record.sequence = uint16_t(index + 1);
        record.source = fifo::Source::normal;
        record.diagnostic = true;
        const auto begin = timer.nowUS();
        fifo::detail::Reader<PCI,Timer>(pci,bar,timer,record).run();
        const auto elapsed = timer.nowUS() - begin;
        record.elapsed = elapsed > fifo::missing ? fifo::missing : uint32_t(elapsed);
        r.fifoWrites += record.writes;
        r.words += record.samples;
        if (record.error == fifo::Error::read) {
            r.present = false;
            return fail(Error::lost);
        }
        if (!record.filled() || record.initial != 0x60202004 || record.final != record.initial ||
            record.previous != 0 || record.adc != 0x8e0 || record.pll != 0)
            return fail(Error::fifoFault);
        for (auto word : record.raw) {
            uint32_t code = (word & 1023) ^ 512;
            if (!code || code == 1023) return fail(Error::clipping);
        }
        return true;
    }
    bool comparable(unsigned index) {
        for (unsigned lane = 0; lane < 4; ++lane) {
            int delta = 0;
            for (unsigned i = lane; i < fifo::count; i += 4) {
                int a = (r.data[index].raw[i] & 1023) ^ 512;
                int b = (r.data[0].raw[i] & 1023) ^ 512;
                delta += a - b;
            }
            if (delta < -4*24 || delta > 4*24) return fail(Error::baseline);
        }
        return true;
    }
public:
    Sweep(PCI *device, uint8_t barIndex, Timer &clock, Report &report)
        : pci(device), bar(barIndex), timer(clock), r(report), start(clock.nowUS()) {}
    void run() {
        // Initial midpoint is only assumed on the same fresh Tomic startup.
        if (!check() || !idle()) return;
        r.atMiddle = true;
        for (unsigned i = 0; i < count; ++i) {
            r.frame = i + 1;
            const auto step = plan[i];
            const bool change = step.channel < 2;
            if (i && (!check() || !idle())) return;
            if (change && !program(step.channel,step.dac)) return;
            const bool captured = collect(i);
            // A disconnected device or a failed serial transaction is terminal.
            // A failed FIFO can only be followed by returning the DAC to the
            // startup value after re-identification. Never issue another arm.
            if (change && (!check() || !program(step.channel,middle))) return;
            if (!captured || !active() || (!change && !comparable(i))) return;
            ++r.valid;
        }
        if (!check() || !idle()) return;
    }
};
} // namespace detail

template<class PCI, class Timer>
void measure(PCI *pci, uint8_t bar, Timer &timer, Report &r, bool eligible) {
    if (!r.attempted || r.frame || r.error != Error::context || !eligible) return;
    const auto start = timer.nowUS();
    r.error = Error::none;
    uint16_t command = 0xffff;
    pci->ConfigurationRead16(4,&command);
    if (command != 0) { r.error = Error::busy; return; }
    pci->ConfigurationWrite16(4,2);
    pci->ConfigurationRead16(4,&command);
    if (command != 2) r.error = Error::decode;
    else detail::Sweep<PCI,Timer>(pci,bar,timer,r).run();
    pci->ConfigurationWrite16(4,0);
    pci->ConfigurationRead16(4,&command);
    r.restored = command == 0;
    if (!r.restored) r.error = Error::pciRestore;
    const auto elapsed = timer.nowUS() - start;
    r.elapsed = elapsed > fifo::missing ? fifo::missing : uint32_t(elapsed);
    if (elapsed >= detail::deadline && r.error == Error::none) r.error = Error::timeout;
    if (!r.ok() && r.error == Error::none) r.error = Error::incomplete;
    if (r.ok()) for (auto &record : r.data) record.pciRestored = true;
}
} // namespace topaz::response
