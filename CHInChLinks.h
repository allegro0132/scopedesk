#pragma once

#include <stdint.h>

// NI X Series DDK, Fig. 1-9. This code only formats a finite, non-repeating
// CHInCh list in ordinary memory. It has no PCI or DriverKit operations.
// A zero linkCount means the geometry or segment count was invalid.
typedef struct {
    uint32_t descriptorsPerLink;
    uint32_t linkCount;
    uint32_t firstLinkBytes;
    uint32_t lastLinkBytes;
    uint64_t allocationBytes;
} PXIeLinkLayout;

static inline PXIeLinkLayout pxieLinkLayout(uint32_t limit, uint32_t segments)
{
    PXIeLinkLayout result = {0, 0, 0, 0, 0};
    if (!segments || limit < 32 || limit > 512 || (limit & (limit - 1))) return result;
    result.descriptorsPerLink = limit / 16 - 1;
    result.linkCount = (segments - 1) / result.descriptorsPerLink + 1;
    result.lastLinkBytes = 16 * (((segments - 1) % result.descriptorsPerLink) + 2);
    result.firstLinkBytes = result.linkCount == 1 ? result.lastLinkBytes : limit;
    result.allocationBytes = (uint64_t)result.linkCount * limit;
    return result;
}

#ifdef __cplusplus
namespace pxie {
struct Segment {
    uint64_t address;
    uint32_t bytes;
};

inline bool fitsAddress(uint64_t address, uint64_t bytes, bool wide)
{
    const uint64_t last = wide ? UINT64_MAX : UINT32_MAX;
    return bytes && address <= last && bytes - 1 <= last - address;
}

inline void putLE64(uint8_t *at, uint64_t value)
{
    for (unsigned i = 0; i != 8; ++i) at[i] = uint8_t(value >> (8 * i));
}

// Addresses here are device-visible IOVAs, never process pointers. The caller
// supplies the mapped segment order for one distinct capture buffer. The list
// storage is a separate contiguous IOVA range. LA64 and MA64 are independent
// negotiated modes, not inferred from the device's capability bit.
inline bool encodeFiniteLinks(uint8_t *dest, uint64_t capacity, uint64_t linkIOVA,
                              uint32_t limit, bool la64, bool ma64,
                              const Segment *payload, uint32_t count,
                              uint64_t expectedBytes)
{
    const auto layout = pxieLinkLayout(limit, count);
    if (!dest || !payload || !layout.linkCount || capacity < layout.allocationBytes ||
        (linkIOVA & 7) || !fitsAddress(linkIOVA, layout.allocationBytes, la64)) return false;
    const uint64_t finalByte = linkIOVA + (layout.allocationBytes - 1);
    // Validate the entire input before altering even the first descriptor.
    for (uint32_t i = 0; i != count; ++i) {
        const auto &s = payload[i];
        if (!fitsAddress(s.address, s.bytes, ma64) || s.bytes > expectedBytes) return false;
        if (s.address <= finalByte && s.address + (s.bytes - 1) >= linkIOVA) return false;
        expectedBytes -= s.bytes;
    }
    if (expectedBytes) return false;

    uint32_t page = 0;
    for (uint32_t i = 0; i != layout.linkCount; ++i) {
        auto block = dest + uint64_t(i) * limit;
        const bool last = i + 1 == layout.linkCount;
        const uint64_t nextSize = i + 2 == layout.linkCount ? layout.lastLinkBytes : limit;
        putLE64(block, last ? uint64_t(1) << 63 : nextSize);
        putLE64(block + 8, last ? 0 : linkIOVA + uint64_t(i + 1) * limit);
        for (uint32_t slot = 16; slot < limit; slot += 16) {
            if (page < count) {
                putLE64(block + slot, payload[page].bytes);
                putLE64(block + slot + 8, payload[page].address);
                ++page;
            } else {
                putLE64(block + slot, 0);
                putLE64(block + slot + 8, 0);
            }
        }
    }
    return true;
}
} // namespace pxie
#endif
