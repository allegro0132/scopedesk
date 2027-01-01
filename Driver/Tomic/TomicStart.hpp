#pragma once
#include "../Topaz/TopazSurvey.hpp"
#include "../Topaz/TopazFifo.hpp"

// Only for the 76d0 two-input board and the pinned NI-SCOPE 26.8 Ohio image.
// The register values are derived from the Tomic driver path. In particular,
// the Chuck variant of the serial map uses incompatible front-end frames.
// No offset, serial selector, payload or timing comes from the user client.
namespace topaz::tomic {
constexpr uint32_t unavailable = 0xffffffff;
constexpr uint32_t expectedWrites = 75 + PXIeSharedClock, expectedFrames = 27;
enum class Stage : uint8_t {
    initial, identify, reference, pll, assertReset, releaseReset, timing,
    channel0, channel1, channel2, adc, memory, trigger, finish, complete,
    lock, adcReady, adcIdentity, testPattern, pulses, deskew, normal, aligned
};
enum class Failure : uint8_t {
    none, incompatible, busy, decode, identity, image, initialState, badRead,
    serial, reset, memory, timeout, inconsistent, restore,
    unlock, adcNotReady, unknownADC, adcHandshake, deskew, flags
};

enum class Step : uint8_t { start, align };
static_assert(PXIeADCMode == 0 || PXIeADCMode == 4);
constexpr uint32_t maxAlignWrites = 2001 + PXIeAlignFixedWrites;
// Startup only ever uses the build default. A scoped port can ask for all
// four cores on input A (8) or C (10). The converter requires the same SYNC
// sequence after every change, so a mode never changes without align().
constexpr bool alignableMode(uint32_t mode) {
    return mode == PXIeADCMode || (PXIeADCMode == 4 && (mode == 8 || mode == 10));
}
constexpr uint32_t pulseCount(uint32_t id) {
    return id == 0x418 ? 1000 : id == 0x41c ? 100 : 0;
}
struct Report {
    Stage stage = Stage::initial;
    Failure error = Failure::none;
    bool restored = false;
    uint32_t writes = 0, frames = 0, polls = 0;
    uint32_t offset = 0, last = unavailable, elapsed = 0;
    uint32_t serial = unavailable, asserted = unavailable, released = unavailable;
    uint32_t memory = unavailable, adc = unavailable, clock = unavailable, pll = unavailable;
    uint32_t control = unavailable, routing = unavailable;
    uint32_t id = unavailable, cycles = 0, deskew = unavailable;
    void encode(Step step, uint64_t *out) const {
        static_assert(PXIeTomicCount == 16);
        out[PXIeTomicResult] = uint64_t(stage) | (uint64_t(error) << 8) |
                               (uint64_t(restored) << 16) | (uint64_t(step) << 17);
        out[PXIeTomicWrites] = writes;
        out[PXIeTomicFrames] = frames;
        out[PXIeTomicPolls] = polls;
        out[PXIeTomicOffset] = offset;
        out[PXIeTomicLast] = last;
        out[PXIeTomicElapsedUS] = elapsed;
        out[PXIeTomicMemory] = memory;
        out[PXIeTomicADC] = adc;
        out[PXIeTomicClock] = clock;
        out[PXIeTomicPLL] = pll;
        out[PXIeTomicFirst] = asserted;
        out[PXIeTomicSecond] = released;
        out[PXIeTomicControlOrID] = step == Step::align ? id : control;
        out[PXIeTomicRoutingOrDeskew] = step == Step::align ? deskew : routing;
        out[PXIeTomicSerialCycles] = uint64_t(serial) | (uint64_t(cycles) << 32);
    }
    bool aligned() const {
        return restored && error == Failure::none && stage == Stage::aligned &&
               id != unavailable && cycles != 0 && cycles == pulseCount(id) &&
               writes >= PXIeAlignFixedWrites + cycles * 2 && writes <= PXIeAlignFixedWrites + 1 + cycles * 2 &&
               frames == PXIeAlignFrames && (memory & 3) == 3 && memory != unavailable &&
               !(adc & 0x10018) && !(pll & 0xc) && (clock & 0x80000000) &&
               clock != unavailable;
    }
    bool succeeded() const {
        return restored && error == Failure::none && stage == Stage::complete &&
               writes == expectedWrites && frames == expectedFrames &&
               (memory & 3) == 3 && memory != unavailable;
    }
};

// Require a successful inventory in this binding. The shadow defaults and
// channel selection below are not a generic fallback for any other revision.
inline bool matches(const inventory::Survey &s) {
    if (!s.succeeded() || s.status != 0x20 || s.ohio != 0x4f68696f ||
        s.options != 0x728 || s.adc != 0x10805 || s.clock != 0x800004c0 ||
        s.pll != 0x0d || s.caps.table.crc != 0x625f ||
        s.caps.reads != 148 || s.caps.nodes != 4) return false;
    constexpr uint16_t fields[][2] = {
        {1,1}, {0x100,0x101}, {0x101,1}, {0x104,0}, {0x105,0x1212},
        {0x106,1024}, {0x107,1024}, {0x108,450}, {0x109,12287},
        {0x10a,507}, {0x10e,112}, {0x10f,100}
    };
    for (auto &f : fields) {
        uint16_t v = 0;
        if (!s.caps.table.get(f[0],v) || v != f[1]) return false;
    }
    return true;
}

namespace detail {
constexpr uint32_t maxDurationUS = 5000000;
constexpr uint32_t maxPolls = 200000;
// Topaz passes tSerial a dedicated bus view (k3804, .text+0xd7df3).
// The DSF map independently puts the command/status/data at 20e54..20e60.
// Every other address used here is already absolute in BAR0.
constexpr uint32_t serialOrigin = 0x1fe00;
constexpr uint32_t serialCommand = serialOrigin + 0x1054;
constexpr uint32_t serialStatus = serialOrigin + 0x1058;
constexpr uint32_t serialLow = serialOrigin + 0x105c;
constexpr uint32_t serialHigh = serialOrigin + 0x1060;
static_assert(serialCommand == 0x20e54 && serialStatus == 0x20e58 &&
              serialLow == 0x20e5c && serialHigh == 0x20e60);
enum class Write : uint32_t {
    command = serialCommand, low = serialLow, high = serialHigh,
    timing = 0x20134, control = 0x20e00, route = 0x20e04,
    source = 0x20e0c, reset = 0x20e14, sync = 0x20e18,
    record = 0x21044, memory = 0x21088,
    adcControl = 0x20100, alignment = 0x20104, lane = 0x20e28
};
constexpr uint32_t resetStatus = 0x20e14, memoryStatus = 0x21030;

// 10 MHz comparison, 2.5 GHz oscillator. P = 16, A = 10, B = 15.
// The last frame repeats F. It does not set the initialization latch bits.
constexpr uint32_t divider = 2500000000u / 10000000u;
constexpr uint32_t functionWord = (1u << 22) | (6u << 18) | (6u << 15) | 0x12;
constexpr uint32_t referenceWord = (1u << 20) | (1u << 2);
constexpr uint32_t counterWord = (divider / 16u << 8) | (divider % 16u << 2) | 1;
static_assert(functionWord == 0x5b0012 && referenceWord == 0x100004 && counterWord == 0xf29);

template<class PCI, class Timer>
class Boot {
    PCI *pci;
    uint8_t bar;
    Timer &timer;
    Report &r;
    uint64_t begin;
    Step step;
    uint32_t budget;
    fifo::Record *pattern;

    bool fail(Failure e) {
        if (r.error == Failure::none) r.error = e;
        return false;
    }
    bool active() {
        if (r.error != Failure::none) return false;
        return timer.nowUS() - begin < maxDurationUS || fail(Failure::timeout);
    }
    bool read(uint32_t reg, uint32_t &dst) {
        if (!active()) return false;
        uint32_t v = unavailable;
        pci->MemoryRead32(bar, reg, &v);
        r.offset = reg;
        dst = r.last = v;
        return v == unavailable ? fail(Failure::badRead) : active();
    }
    bool write(Write reg, uint32_t value) {
        if (!active() || r.writes >= budget) return fail(Failure::inconsistent);
        pci->MemoryWrite32(bar, uint32_t(reg), value);
        ++r.writes;
        return true;
    }
    bool waitFor(uint32_t reg, uint32_t mask, uint32_t expected, uint32_t &raw,
                 uint32_t limit, Failure timeout, bool confirm = true) {
        const uint64_t since = timer.nowUS();
        for (;;) {
            if (++r.polls > maxPolls || timer.nowUS() - since >= limit)
                return fail(timeout);
            if (!read(reg,raw)) return false;
            if (timer.nowUS() - since >= limit) return fail(timeout);
            if ((raw & mask) == expected) {
                if (!confirm) return true;
                if (!read(reg,raw)) return false;
                if (timer.nowUS() - since >= limit) return fail(timeout);
                return (raw & mask) == expected || fail(timeout);
            }
            timer.pause();
        }
    }
    bool ready() {
        return waitFor(serialStatus,1,1,r.serial,50000,Failure::serial,false);
    }
    bool send(uint32_t command, uint64_t value) {
        // width is encoded minus one. Only the fixed 37-bit transfers use
        // the upper data register. Preserve explicit upper zero writes.
        const uint32_t bits = ((command >> 8) & 127) + 1;
        if (r.frames >= expectedFrames || (bits != 8 && bits != 16 && bits != 24 && bits != 37) ||
            (value >> bits) != 0) return fail(Failure::inconsistent);
        if (!ready() || (bits == 37 && !write(Write::high,uint32_t(value >> 32))) ||
            !write(Write::low,uint32_t(value)) || !write(Write::command,command) ||
            !ready()) return false;
        ++r.frames;
        return true;
    }
    bool settle(uint32_t us) {
        if (!active()) return false;
        const uint64_t start = timer.nowUS();
        timer.delayUS(us);
        return (timer.nowUS() - start >= us && active()) || fail(Failure::timeout);
    }
    bool checkImage() {
        constexpr uint32_t id[][2] = {
            {0,pxie::chipID}, {0x10ac,pxie::twoChannel}, {0xc,0x50489030},
            {0x10,0x02090004}, {0x1c,0x2000}, {0x448,0x20}, {0x20000,0x4f68696f}
        };
        for (auto &item : id) {
            uint32_t observed;
            if (!read(item[0],observed)) return false;
            if (observed != item[1]) return fail(item[0] == 0x448 || item[0] == 0x20000
                                                 ? Failure::image : Failure::identity);
        }
        return true;
    }
    bool checkInitial() {
        r.stage = Stage::identify;
        uint32_t options;
        if (!checkImage() || !read(0x20010,options) || !read(0x20100,r.adc) ||
            !read(0x20e08,r.clock) || !read(resetStatus,r.pll)) return false;
        return (options == 0x728 && r.adc == 0x10805 && r.clock == 0x800004c0 &&
                r.pll == 0xd) || fail(Failure::initialState);
    }
    bool clock() {
        r.stage = Stage::reference;
        // Tomic setup, k9422. The DSF shadow reset values are 0x14 and
        // 0xfc, not the zeros used during the first constructor pass.
        if (!send(0x02520701,0x80) || !write(Write::route,0x214) ||
            !write(Write::control,0xff)) return false;
        if constexpr (PXIeSharedClock != 0) {
            // Tomic PXI selector 4, PXI_Clk10 -> ReferenceClock. Use the
            // original PLL configuration only after the new mux reads back.
            if (!read(0x20e00,r.control)) return false;
            if (r.control!=0xff) return fail(Failure::inconsistent);
            if (!write(Write::control,PXIeClockControl) || !read(0x20e00,r.control)) return false;
            if (r.control!=PXIeClockControl) return fail(Failure::inconsistent);
        }
        r.stage = Stage::pll;
        for (auto word : pllWords) if (!send(0x020a1710,word)) return false;
        r.stage = Stage::assertReset;
        if (!write(Write::reset,1) ||
            !waitFor(resetStatus,4,4,r.asserted,1000000,Failure::reset)) return false;
        r.stage = Stage::releaseReset;
        if (!write(Write::reset,2) ||
            !waitFor(resetStatus,4,0,r.released,1000000,Failure::reset)) return false;
        r.stage = Stage::timing;
        return write(Write::route,0x10214) && write(Write::sync,1) &&
               write(Write::sync,2) && write(Write::timing,0x60000000) &&
               write(Write::route,0x10211);
    }
    static constexpr uint32_t pllWords[] = {functionWord,referenceWord,counterWord,functionWord};
    bool channels() {
        // 76d0 selects three internal channel objects. There are only two
        // waveform inputs. Serialize their overlapping 42650 us timers.
        for (unsigned slot = 0; slot < 3; ++slot) {
            r.stage = Stage(unsigned(Stage::channel0) + slot);
            const uint32_t command = 0x0f422410 + (slot << 18);
            const uint32_t data = 0x180000 + (slot << 16);
            if (!send(command,0x01000000) || !send(0x025e0701,0) || !settle(1000) ||
                !send(0x065a1701,data | 0x8000) || !send(0x060e1701,data) ||
                !send(command,0x4111fd6ddULL) || !send(0x025e0701,0) ||
                !settle(42650)) return false;
        }
        r.stage = Stage::adc;
        return send(0x02021710,0x810100) && write(Write::source,0x20);
    }
    bool memory() {
        r.stage = Stage::memory;
        uint32_t flush = 0;
        if (!write(Write::memory,1) || !read(0x2000c,flush) ||
            !write(Write::memory,2) || !read(0x2000c,flush) ||
            !waitFor(memoryStatus,1,1,r.memory,2000000,Failure::memory) ||
            !waitFor(memoryStatus,2,2,r.memory,2000000,Failure::memory)) return false;
        if ((r.memory & 3) != 3) return fail(Failure::memory);
        r.stage = Stage::trigger;
        return write(Write::source,0x200020) && send(0x02520701,0x80) &&
               write(Write::source,0x20002e) && send(0x06561701,0x180000) &&
               send(0x06561701,0x190000) && settle(500) && read(0x20100,r.adc) &&
               write(Write::record,0x40020000);
    }
    // ADC control has separate pulse and status definitions. A command
    // is acknowledged when both read bits (0,2) reflect the requested state.
    bool adcState(bool high) {
        return write(Write::adcControl,high ? 1 : 2) &&
               waitFor(0x20100,5,high ? 5 : 0,r.adc,100000,Failure::adcHandshake);
    }
    bool adcID(uint32_t &id) {
        // Serial target zero, register zero. This is not the board EEPROM bus.
        uint32_t data;
        if (!send(0x02020f10,0) || !ready() || !write(Write::command,0x02031710) ||
            !ready() || !read(serialLow,data)) return false;
        ++r.frames;
        id = data & 0xffff;
        return pulseCount(id) != 0 || fail(Failure::unknownADC);
    }
    bool lock() {
        r.stage = Stage::identify;
        uint32_t options;
        if (!checkImage() || !read(0x20010,options)) return false;
        if (options != 0x728) return fail(Failure::incompatible);
        if (!read(memoryStatus,r.memory) || !read(0x20e00,r.control) ||
            !read(0x20e04,r.routing)) return false;
        if ((r.memory & 3) != 3 || r.control != dma::expectedClock(timer,0) || r.routing != 0x10211)
            return fail(Failure::initialState);
        r.stage = Stage::lock;
        if (!read(resetStatus,r.pll)) return false;
        if (r.pll & 4) return fail(Failure::reset);
        // Acknowledge the historical unlock flag once. Keep the two
        // observations separate, with no further clear or retry in between.
        if (!write(Write::reset,4) || !settle(700000) ||
            !read(resetStatus,r.asserted)) return false;
        if (r.asserted & 0xc) return fail(Failure::unlock);
        if (!settle(1000) || !read(resetStatus,r.released)) return false;
        r.pll = r.released;
        return !(r.pll & 0xc) || fail(Failure::unlock);
    }
    void align() {
        const uint32_t mode = dma::converterMode(timer,0);
        if (!alignableMode(mode)) { fail(Failure::incompatible); return; }
        if (!lock()) return;
        r.stage = Stage::adcReady;
        if (!waitFor(0x20e08,0x80000000,0x80000000,r.clock,1000000,Failure::adcNotReady) ||
            !read(0x20100,r.adc)) return;
        if ((r.adc & 5) == 5) {
            if (!adcState(false)) return;
        } else if (r.adc & 5) {
            fail(Failure::adcHandshake);
            return;
        }
        r.stage = Stage::adcIdentity;
        if (!adcID(r.id)) return;
        const uint32_t count = pulseCount(r.id);
        budget = 1 + PXIeAlignFixedWrites + 2 * count;
        r.stage = Stage::testPattern;
        uint32_t second;
        // NI k11778 selects the cores before k11777 enters its test pattern.
        // Retain the independently checked identity guard above.
        if constexpr (PXIeADCMode == 4)
            if (!send(0x02021710,0x810100 | mode)) return;
        if (!send(0x02021710,0x850001) || !send(0x02021710,0x811180 | mode) ||
            !adcID(second)) return;
        if (second != r.id) { fail(Failure::unknownADC); return; }
        r.stage = Stage::pulses;
        // The count is part of the conditioning sequence, not an error retry.
        // Every assertion and release must complete on the first command.
        for (; r.cycles < count; ++r.cycles)
            if (!adcState(true) || !adcState(false)) return;
        r.stage = Stage::deskew;
        if (!adcState(true) || !write(Write::alignment,0x28040028) ||
            !write(Write::timing,0x6801e848) || !adcState(false) ||
            !waitFor(0x20100,0x40,0x40,r.adc,1000000,Failure::deskew) ||
            !read(0x20108,r.deskew) ||
            !waitFor(0x20100,0x40,0x40,r.adc,1000000,Failure::deskew) ||
            !write(Write::adcControl,0x80) ||
            !waitFor(0x20100,0x20,0x20,r.adc,1000000,Failure::deskew) ||
            !write(Write::adcControl,0x100) || !write(Write::adcControl,0x10000) ||
            !write(Write::lane,1) || !write(Write::lane,0x101)) return;
        if (pattern) {
            // Observe the already running ADC diagnostic pattern. The snapshot
            // has its own counters. A clean timeout must still exit test mode.
            if (!settle(500)) return;
            fifo::sample(pci,bar,timer,*pattern,fifo::Source::pattern,
                         r.id == 0x41c && r.cycles == 100);
            if (pattern->error == fifo::Error::read) {
                fail(Failure::badRead);
                return;
            }
            if (!checkImage()) return;
        }
        r.stage = Stage::normal;
        // Leave the ADC's internal pattern mode. No user data is acquired.
        // k11776 reasserts the data format before clearing the pattern bit.
        if constexpr (PXIeADCMode == 4)
            if (!send(0x02021710,0x811180 | mode)) return;
        if (!send(0x02021710,0x810180 | mode) || !settle(500) || !checkImage() ||
            !read(0x20100,r.adc) || !read(0x20e08,r.clock) ||
            !read(resetStatus,r.pll) || !read(memoryStatus,r.memory) || !active()) return;
        if ((r.adc & 0x10018) || !(r.clock & 0x80000000) || (r.pll & 0xc) ||
            (r.memory & 3) != 3) { fail(Failure::flags); return; }
        if (r.writes < budget - 1 || r.writes > budget || r.frames != PXIeAlignFrames) {
            fail(Failure::inconsistent);
            return;
        }
        r.stage = Stage::aligned;
    }
public:
    Boot(PCI *device, uint8_t index, Timer &t, Report &result, uint64_t start, Step request, fifo::Record *snapshot)
        : pci(device), bar(index), timer(t), r(result), begin(start), step(request),
          budget(request == Step::start ? expectedWrites : maxAlignWrites), pattern(snapshot) {}
    void run() {
        if (step == Step::align) { align(); return; }
        if (!checkInitial() || !clock() || !channels() || !memory()) return;
        r.stage = Stage::finish;
        if (!checkImage() || !read(0x20e00,r.control) || !read(0x20e04,r.routing) ||
            !read(0x20e08,r.clock) || !read(resetStatus,r.pll) ||
            !read(memoryStatus,r.memory) || !read(0x20100,r.adc) || !active()) return;
        if (r.control != PXIeClockControl || r.routing != 0x10211 ||
            (r.memory & 3) != 3 || (r.pll & 4) != 0 ||
            r.writes != expectedWrites || r.frames != expectedFrames) {
            fail(Failure::inconsistent);
            return;
        }
        r.stage = Stage::complete;
    }
};
} // namespace detail

template<class PCI, class Timer>
Report perform(PCI *pci, uint8_t bar, Timer &timer, bool eligible, Step step, fifo::Record *pattern = nullptr) {
    Report r;
    if (!eligible || (step != Step::start && step != Step::align)) {
        r.error = Failure::incompatible;
        return r;
    }
    const auto begin = timer.nowUS();
    uint16_t before = 0xffff, enabled = 0xffff, after = 0xffff;
    pci->ConfigurationRead16(4,&before);
    if (before != 0) { r.error = Failure::busy; return r; }
    pci->ConfigurationWrite16(4,2);
    pci->ConfigurationRead16(4,&enabled);
    if (enabled != 2) r.error = Failure::decode;
    else detail::Boot<PCI,Timer>(pci,bar,timer,r,begin,step,pattern).run();
    pci->ConfigurationWrite16(4,before);
    pci->ConfigurationRead16(4,&after);
    r.restored = after == before;
    if (!r.restored) r.error = Failure::restore;
    if (pattern && step == Step::align) pattern->pciRestored = r.restored;
    const auto total = timer.nowUS() - begin;
    r.elapsed = total > unavailable ? unavailable : uint32_t(total);
    return r;
}
template<class PCI, class Timer>
Report start(PCI *pci, uint8_t bar, Timer &timer, bool approvedInventory) {
    return perform(pci,bar,timer,approvedInventory,Step::start);
}
} // namespace topaz::tomic
