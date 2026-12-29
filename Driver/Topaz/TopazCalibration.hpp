#pragma once
#include "TopazSurvey.hpp"

// One immutable image per binding. There is no address, length, SPI command
// or payload from user space. Keep numeric tables and sanitized service fields.
namespace topaz::calibration {
constexpr uint32_t length = 0x7000, missing = 0xffffffff;
constexpr uint64_t maxUS = 5000000;
constexpr uint32_t all = 0x3f;
constexpr uint32_t mask = (1u << 3) | (1u << 5);
constexpr unsigned pages = 8, bytesPerPage = length / pages;
static_assert(length == pages * bytesPerPage && bytesPerPage < 3840);
static_assert(PXIeCalibrationPages == pages && PXIeCalibrationBytes == bytesPerPage &&
              PXIeCalibrationScalars == 16 && PXIeStreamPageScalars == 4);
struct Area { uint32_t checksum, begin, end; };
constexpr Area sections[] = {
    {0, 4, 123}, {123, 128, 160}, {256, 260, 358}, {384, 388, 7816},
    {7820, 7824, 7906}, {8036, 8040, length}
};

enum class Error : uint32_t {
    none, context, offset, busy, decode, identity, aperture, command,
    timeout, select, restorePage, restorePCI, checksum, uniform
};

constexpr bool validBase(uint32_t base) {
    // The 0x625f inventory on these 5160s places the object in page zero.
    // Keep the new exception exact. No other page-zero start is authorized.
    return base == 0x500 || (base >= 0x1000 && !(base & 3) &&
                             base <= inventory::addressLimit - length);
}

inline uint32_t baseOf(const inventory::Survey &r) {
    uint16_t v;
    return r.succeeded() && r.caps.nodes == 4 && r.caps.reads == 148 &&
           r.caps.table.crc == 0x625f && r.caps.table.get(0x46, v) ? v : missing;
}

// The two NI calendar records have identical layouts. Keep no opaque
// record, identity, padding, password or user data. The clock is a civil
// value. A zone offset is not among these fields.
struct ServiceRecord {
    uint64_t clock = 0, readings = 0;
    static constexpr uint64_t hasTemperature = uint64_t(1) << 48;

    static constexpr bool valid(unsigned y, unsigned m, unsigned d, unsigned h, unsigned minute, unsigned s) {
        if (!y || y > 9999 || !m || m > 12 || !d || h > 23 || minute > 59 || s > 59) return false;
        bool leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0);
        if (m == 2) return d <= (leap ? 29u : 28u);
        return d <= (m == 4 || m == 6 || m == 9 || m == 11 ? 30u : 31u);
    }

    static ServiceRecord read(const uint8_t *p) {
        ServiceRecord result{};
        unsigned year = p[5] | (unsigned(p[6]) << 8);
        if (valid(year, p[4], p[3], p[2], p[1], p[0])) {
            for (unsigned i = 0; i < 7; ++i) result.clock |= uint64_t(p[i]) << (i * 8);
        }
        unsigned count = p[16] | (unsigned(p[17]) << 8);
        if (count && count != 0xffff) result.readings = uint64_t(count) << 32;
        // The NI constructor initializes absent fields to zero. Require a
        // date or a populated counter before interpreting a temperature.
        if (result.clock || result.readings) {
            uint32_t bits = 0;
            for (unsigned i = 0; i < 4; ++i) bits |= uint32_t(p[18+i]) << (i * 8);
            // Binary32 magnitude, no floating point in the driver. The
            // ±200 C display bound is independent of board qualification.
            const uint32_t magnitude = bits & 0x7fffffff;
            if (!magnitude || (magnitude >= 0x00800000 && magnitude <= 0x43480000))
                result.readings |= hasTemperature | bits;
        }
        return result;
    }
};
static_assert(sections[2].begin == 260 && sections[4].begin == 7824 &&
              sections[2].begin + 22 <= sections[2].end && sections[4].begin + 22 <= sections[4].end);
static_assert(PXIeCalibrationFirst + PXIeCalibrationPages <= PXIeTrimStart &&
              PXIeTrimQuery < PXIeCalibrationHistory && PXIeCalibrationHistory < PXIeAnalogStart &&
              PXIeCalibrationHistoryScalars == 16);

// NI 26.8 map fields 42 and 136. Inspect only the two physical input
// slots before redaction. A pair of populated fields is evidence of data,
// never sufficient permission to generate a CableSense pulse.
struct CableEvidence {
    uint32_t revision = 0, channels = 0;
    bool blank = false;
    static CableEvidence read(const uint8_t *image, uint32_t uniform) {
        CableEvidence result{};
        static_assert(sections[0].begin <= 24 && 24 < sections[0].end);
        static_assert(sections[1].begin == 128 && sections[1].end == 160);
        if (!(uniform & 1u)) result.revision = image[24];
        result.blank = (uniform & 2u) != 0;
        if (result.blank || result.revision < 3 || result.revision == 255) return result;
        for (unsigned ch = 0; ch < 2; ++ch) {
            const auto p = image + 128 + ch*4;
            // Exclude zero, subnormal, NaN, infinity and erased words.
            const unsigned exponent = (unsigned(p[3] & 0x7f) << 1) | (p[2] >> 7);
            if (exponent && exponent < 255) result.channels |= 1u << ch;
        }
        return result;
    }
};

struct Result {
    Error error = Error::context;
    uint32_t offset = missing, count = 0, changes = 0;
    uint32_t matched = 0, uniform = 0;
    uint16_t expected[6]{}, actual[6]{};
    uint64_t elapsed = 0;
    bool restoredPage = false, restoredPCI = false;
    ServiceRecord externalCal{}, selfCal{};
    CableEvidence cable{};
    uint8_t image[length]{};

    bool ok() const {
        return error == Error::none && validBase(offset) && count == length &&
               matched == all && !(uniform & mask) && restoredPage && restoredPCI &&
               changes == 1u + (offset >= 4096) +
                          ((offset + length - 1) >> 12) - (offset >> 12);
    }
    // All 16 scalars are defined on every path. Never publish factory
    // fields, serial data, a raw EEPROM file or reserved EEPROM bytes.
    void encode(uint64_t *out, uint64_t entry) const {
        out[0] = PXIeStampAPI;
        out[1] = entry;
        out[2] = uint32_t(error);
        out[3] = offset;
        out[4] = count;
        out[5] = changes;
        out[6] = elapsed;
        out[7] = uint32_t(restoredPage) | uint32_t(restoredPCI) << 1 | uint32_t(ok()) << 2;
        out[8] = matched;
        out[9] = uniform;
        for (unsigned i = 0; i < 6; ++i)
            out[10+i] = expected[i] | uint32_t(actual[i]) << 16;
    }
    bool encodeHistory(uint64_t *out, uint64_t entry) const {
        if (!ok() || !entry || !out) return false;
        out[0] = PXIeStampAPI;
        out[1] = entry;
        out[2] = PXIeCalibrationHistory;
        out[3] = offset;
        out[4] = elapsed;
        out[5] = uniform;
        for (unsigned i = 0; i < 6; ++i) out[6+i] = actual[i];
        out[12] = externalCal.clock;
        out[13] = externalCal.readings;
        out[14] = selfCal.clock;
        out[15] = selfCal.readings;
        return true;
    }
    void clear(uint32_t begin = 0, uint32_t end = length) {
        for (uint32_t i = begin; i < end; ++i) image[i] = 0;
    }
    void check() {
        if (error == Error::none && count == length && restoredPage && restoredPCI) {
            for (unsigned i = 0; i < 6; ++i) {
                const auto &a = sections[i];
                expected[i] = uint16_t(image[a.checksum] | (uint16_t(image[a.checksum+1]) << 8));
                bool same = true;
                uint32_t sum = 0;
                for (auto j = a.begin; j < a.end; ++j) {
                    sum += image[j];
                    if (image[j] != image[a.begin]) same = false;
                }
                actual[i] = uint16_t(sum);
                if (expected[i] == actual[i]) matched |= 1u << i;
                if (same) uniform |= 1u << i;
            }
            if (matched != all) error = Error::checksum;
            else if (uniform & mask) error = Error::uniform;
        }
        if (!ok()) { externalCal = {}; selfCal = {}; cable = {}; clear(); return; }
        cable = CableEvidence::read(image, uniform);
        externalCal = (uniform & (1u << 2)) ? ServiceRecord{} : ServiceRecord::read(image + sections[2].begin);
        selfCal = (uniform & (1u << 4)) ? ServiceRecord{} : ServiceRecord::read(image + sections[4].begin);
        clear(0, sections[3].begin);
        clear(sections[3].end, sections[5].begin);
    }
    const uint8_t *page(unsigned n) const {
        return ok() && n < pages ? image + n * bytesPerPage : nullptr;
    }
};

template<class PCI, class Timer>
void inspect(PCI *pci, uint8_t bar, Timer &timer, Result &r, uint64_t start, const uint32_t *online) {
    using namespace inventory;
    auto id = pxie::identify<true>(pci, bar, 2);
    if (id.status != pxie::IDStatus::matched || id.fpga != pxie::FPGAProbe::matched ||
        id.configStatus != 0x20 || id.fpgaSignature != 0x4f68696f) {
        r.error = Error::identity;
        return;
    }
    auto get = [&](uint32_t addr) {
        uint32_t value = missing;
        pci->MemoryRead32(bar, addr, &value);
        return value;
    };
    if (get(0xc0) != 0x508c || get(0x100) != 0x20091 ||
        get(detail::pageRegister) != 0) {
        r.error = Error::aperture;
        return;
    }
    auto readMode = [&] {
        return get(detail::spiRegister) == detail::expectedMode &&
               get(detail::commandRegister) == detail::expectedCommand;
    };
    detail::Window<PCI, Timer> w{pci, bar, timer, Geometry::decode(0x508c), start, 0};
    r.error = Error::none;
    for (uint32_t i = 0; i < length; ++i) {
        const auto pos = r.offset + i;
        const auto wanted = pos & ~4095u;
        if (online && !__atomic_load_n(online, __ATOMIC_ACQUIRE)) { r.error = Error::context; break; }
        auto now = timer.nowUS();
        if (now - start >= maxUS) { r.error = Error::timeout; break; }
        // Page zero needs no select, but still requires a mode check before byte 0.
        if ((i == 0 || wanted != w.page) && !readMode()) { r.error = Error::command; break; }
        if (wanted != w.page) {
            ++r.changes;
            if (!w.select(wanted)) { r.error = Error::select; break; }
            w.start = now; // independent half-second bound per aperture page
        }
        if (!w.readByte(pos, r.image[i])) { r.error = Error::timeout; break; }
        ++r.count;
    }
    if (w.pageChanged) {
        ++r.changes;
        if (!w.setPage(0)) r.error = Error::restorePage;
    }
    r.restoredPage = get(detail::pageRegister) == 0 && readMode();
    if (!r.restoredPage && r.error == Error::none) r.error = Error::restorePage;
}

template<class PCI, class Timer>
void load(PCI *pci, uint8_t bar, Timer &timer, uint32_t base, Result &r, const uint32_t *online=nullptr) {
    if (r.error != Error::context || r.count != 0 || r.offset != missing) return;
    r.offset = base;
    if (online && !__atomic_load_n(online, __ATOMIC_ACQUIRE)) return;
    if (!validBase(base)) { r.error = Error::offset; return; }
    const auto start = timer.nowUS();
    uint16_t before = 0xffff, enabled = 0xffff, after = 0xffff;
    pci->ConfigurationRead16(4, &before);
    if (before != 0) { r.error = Error::busy; return; }
    pci->ConfigurationWrite16(4, 2);
    pci->ConfigurationRead16(4, &enabled);
    if (enabled != 2) r.error = Error::decode;
    else inspect(pci, bar, timer, r, start, online);
    pci->ConfigurationWrite16(4, 0);
    pci->ConfigurationRead16(4, &after);
    r.restoredPCI = after == 0;
    if (!r.restoredPCI) r.error = Error::restorePCI;
    r.elapsed = timer.nowUS() - start;
    if (r.elapsed >= maxUS && r.error == Error::none) r.error = Error::timeout;
    r.check();
}
} // namespace topaz::calibration
