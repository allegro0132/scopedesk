#pragma once
#include "../InterfaceID.hpp"
#include "../../Shared/Headers/TopazAPI.h"
#include "TopazCapabilities.hpp"

// NI-SCOPE 26.8.0f236, 76d0 only. Inventory is serialized with the loader.
// No caller-chosen offsets, EEPROM opcodes or device writes are accepted.
namespace topaz::inventory {
constexpr unsigned maxReads = 12 + maxNodes * 4 + 4 + 4 * (maxPairs + 1) + 4;
static_assert(maxReads == 216);

enum class Failure : uint8_t {
    none, busy, decode, identity, fpga, unavailable, geometry, mode,
    setup, table, restoreSPI, restorePCI
};

struct Survey {
    Failure error = Failure::none;
    uint32_t status = 0, ohio = 0, descriptor = 0, page = 0, routing = 0;
    uint32_t spi = 0, command = 0, options = 0, adc = 0, clock = 0, pll = 0;
    bool restoredPCI = false, restoredSPI = true;
    Result caps{};

    bool succeeded() const {
        return error == Failure::none && restoredPCI && restoredSPI && caps.error == Error::none;
    }
    void encode(uint64_t *out) const {
        // Keep the ABI below the 16-scalar limit and omit all unidentified tags.
        out[PXIeSurveyResult] = uint64_t(error) | (uint64_t(caps.error) << 8) |
            (uint64_t(restoredPCI) << 16) | (uint64_t(restoredSPI) << 17) |
            (uint64_t(caps.reads) << 24);
        out[PXIeSurveyStatus] = status;
        out[PXIeSurveyOhio] = ohio;
        out[PXIeSurveyWindow] = descriptor;
        out[PXIeSurveyPage] = page;
        out[PXIeSurveyRouting] = routing;
        out[PXIeSurveySPI] = spi;
        out[PXIeSurveyCommand] = command;
        out[PXIeSurveyOptions] = options;
        out[PXIeSurveyADC] = adc;
        out[PXIeSurveyClock] = clock;
        out[PXIeSurveyPLL] = pll;
        out[PXIeSurveyValid] = uint64_t(caps.nodes) << 48;
        out[PXIeSurveyVersions] = out[PXIeSurveyRAM] = out[PXIeSurveyTiming] = 0;
        if (!succeeded()) return;
        out[PXIeSurveyValid] |= caps.table.crc;
        constexpr uint16_t selected[] = {1, 0x100, 0x101, 0x104, 0x105, 0x106, 0x107, 0x108,
                                         0x109, 0x10a, 0x10e, 0x10f};
        for (unsigned i = 0; i < 12; ++i) {
            uint16_t val;
            if (caps.table.get(selected[i], val)) {
                out[PXIeSurveyValid] |= uint64_t(1) << (16 + i);
                out[PXIeSurveyVersions + i / 4] |= uint64_t(val) << (16 * (i % 4));
            }
        }
    }
};
static_assert(PXIeSurveyCount == 16);

struct Geometry {
    uint32_t base, bytes;
    static Geometry decode(uint32_t descriptor) {
        const uint32_t begin = descriptor & 0xffffff00;
        const unsigned exponent = descriptor & 31;
        if (!(descriptor & 0x80) || exponent < 8 || exponent > 16) return {};
        const uint32_t size = 1u << exponent;
        // Keep out of CHInCh control space and all 16 DMA channels [0x2000,0x3000).
        // No access through the application aperture [0x20000,0x40000).
        if (begin < 0x3000 || begin > 0x20000 - size || (begin & (size - 1))) return {};
        return {begin, size};
    }
};

namespace detail {
constexpr uint32_t invalid = 0xffffffff;
constexpr uint32_t pageRegister = 0xe0, spiRegister = 0x584, commandRegister = 0x58c;
// Pinned to the A-card observations. The live routine never writes an SPI
// configuration or opcode. Only page changes require a BAR write.
constexpr uint32_t expectedMode = 0x80100808, expectedCommand = 0x00030006;
template<class PCI, class Timer>
struct Window {
    PCI *pci;
    uint8_t bar;
    Timer &timer;
    Geometry geometry;
    uint64_t start;
    uint32_t page;
    bool pageChanged = false;

    bool setPage(uint32_t v) {
        if (v >= addressLimit || (v & (geometry.bytes - 1))) return false;
        pci->MemoryWrite32(bar, pageRegister, v);
        uint32_t actual = invalid;
        pci->MemoryRead32(bar, pageRegister, &actual);
        return actual == v;
    }
    bool select(uint32_t next) {
        if (page == next) return true;
        pageChanged = true;
        if (!setPage(next)) { page = invalid; return false; }
        page = next;
        return true;
    }
    bool readByte(uint32_t pos, uint8_t &v) {
        if (pos >= addressLimit || timer.nowUS() - start >= 500000 ||
            !select(pos & ~(geometry.bytes - 1))) return false;
        // No MemoryWrite8 path. Only fixed, validated inventory and calibration readers reach here.
        v = 0xff;
        pci->MemoryRead8(bar, geometry.base + (pos & (geometry.bytes - 1)), &v);
        // 0xff is also legal data. The pointer/format checks and CRC are mandatory.
        return true;
    }
    bool restore(const Survey &r) {
        return !pageChanged || page == r.page || setPage(r.page);
    }
};

template<class PCI, class Timer>
void inspect(PCI *pci, uint8_t bar, Timer &timer, Survey &r) {
    // identify() will only read ID/capability fields with decode already enabled.
    auto id = pxie::identify<true>(pci, bar, 2);
    if (id.status != pxie::IDStatus::matched) {
        r.error = Failure::identity;
        return;
    }
    r.status = id.configStatus;
    r.ohio = id.fpgaSignature;
    if (id.fpga != pxie::FPGAProbe::matched) {
        r.error = Failure::fpga;
        return;
    }
    auto get = [&](uint32_t offset, uint32_t &v) {
        v = invalid;
        pci->MemoryRead32(bar, offset, &v);
        return v != invalid;
    };
    if (!get(0xc0, r.descriptor) || !get(pageRegister, r.page) || !get(0x100, r.routing) ||
        !get(spiRegister, r.spi) || !get(commandRegister, r.command) ||
        !get(0x20010, r.options) || !get(0x20100, r.adc) ||
        !get(0x20e08, r.clock) || !get(0x20e14, r.pll)) {
        r.error = Failure::unavailable;
        return;
    }
    const auto geometry = Geometry::decode(r.descriptor);
    if (r.descriptor != 0x508c || geometry.base != 0x5000 || geometry.bytes != 4096 ||
        r.page != 0 || r.routing != 0x20091) {
        r.error = Failure::geometry;
        return;
    }
    if (r.spi != expectedMode || r.command != expectedCommand) {
        r.error = Failure::mode;
        return;
    }
    Window<PCI, Timer> w{pci, bar, timer, geometry, timer.nowUS(), r.page};
    r.caps = readCapabilities(w);
    if (r.caps.error != Error::none) r.error = Failure::table;
    r.restoredSPI = w.restore(r);
    if (!r.restoredSPI) r.error = Failure::restoreSPI;
}
} // namespace detail

template<class PCI, class Timer>
Survey survey(PCI *pci, uint8_t bar, Timer &timer) {
    Survey result;
    uint16_t before = 0xffff, enabled = 0xffff, after = 0xffff;
    pci->ConfigurationRead16(4, &before);
    if (before != 0) {
        result.error = Failure::busy;
        return result;
    }
    pci->ConfigurationWrite16(4, 2);
    pci->ConfigurationRead16(4, &enabled);
    if (enabled != 2) result.error = Failure::decode;
    else detail::inspect(pci, bar, timer, result);
    pci->ConfigurationWrite16(4, before);
    pci->ConfigurationRead16(4, &after);
    result.restoredPCI = after == before;
    if (!result.restoredPCI) result.error = Failure::restorePCI;
    return result;
}
} // namespace topaz::inventory
