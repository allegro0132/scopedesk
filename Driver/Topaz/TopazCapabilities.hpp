#pragma once
#include <stdint.h>

// Topaz type-1 capability node. The source abstraction only reads single bytes.
// It has no PCI, command, calibration write, or bulk transfer interface.
namespace topaz::inventory {
enum class Error : uint32_t {
    none, io, bounds, selection, directory, loop, depth, missing, size,
    version, duplicate, checksum, incomplete
};

constexpr uint32_t addressLimit = 1u << 16;
constexpr unsigned maxNodes = 16, maxPairs = 32;
constexpr uint16_t tags[] = {
    1, 0x40, 0x42, 0x46, 0x100, 0x101, 0x102, 0x103, 0x104, 0x105, 0x106,
    0x107, 0x108, 0x109, 0x10a, 0x10b, 0x10c, 0x10d, 0x10e, 0x10f, 0x113
};
constexpr unsigned tagCount = sizeof(tags) / sizeof(tags[0]);
static_assert(tagCount <= 32);

struct Table {
    uint32_t present = 0;
    uint16_t fields[tagCount]{};
    uint16_t crc = 0;

    static constexpr int index(uint16_t tag) {
        for (unsigned i = 0; i < tagCount; ++i) if (tags[i] == tag) return int(i);
        return -1;
    }
    bool has(uint16_t tag) const {
        int i = index(tag);
        return i >= 0 && (present & (1u << i));
    }
    // Preserve a missing value as missing, including for older table revisions.
    bool get(uint16_t tag, uint16_t &out) const {
        if (!has(tag)) return false;
        out = fields[index(tag)];
        return true;
    }
};

struct Result {
    Error error = Error::incomplete;
    Table table{};
    uint32_t reads = 0;
    unsigned nodes = 0;
};

constexpr uint16_t updateCRC(uint16_t state, uint8_t v) {
    state ^= v;
    for (unsigned i = 0; i < 8; ++i)
        state = uint16_t((state >> 1) ^ ((state & 1) ? 0xa001u : 0u));
    return state;
}

// Restrict the parser to the subset observed in the 26.8 Linux driver.
// Fail closed instead of following unbounded pointers or unrecognized versions.
template<class Reader>
Result readCapabilities(Reader &reader)
{
    Result result;
    Table candidate;
    auto fail = [&](Error error) {
        result.error = error;
        return result;
    };
    auto read32 = [&](uint32_t pos, uint32_t &word, bool body = false) {
        if (pos > addressLimit - 4 || (pos & 3)) {
            result.error = Error::bounds;
            return false;
        }
        word = 0;
        for (unsigned i = 0; i < 4; ++i) {
            uint8_t v = 0;
            ++result.reads;
            if (!reader.readByte(pos + i, v)) {
                result.error = Error::io;
                return false;
            }
            if (body) candidate.crc = updateCRC(candidate.crc, v);
            word |= uint32_t(v) << (8 * i);
        }
        return true;
    };

    uint32_t selectorAddr, selector, node;
    if (!read32(0x0c, selectorAddr)) return result;
    if (selectorAddr < 0x18) return fail(Error::selection);
    if (!read32(selectorAddr, selector)) return result;
    if (selector > 1) return fail(Error::selection);
    if (!read32(0x10 + 4 * selector, node)) return result;
    uint32_t visited[maxNodes]{};
    for (;;) {
        if (!node) return fail(Error::missing);
        if (node < 0x18 || node == selectorAddr) return fail(Error::directory);
        for (unsigned i = 0; i < result.nodes; ++i)
            if (visited[i] == node) return fail(Error::loop);
        if (result.nodes == maxNodes) return fail(Error::depth);
        visited[result.nodes++] = node;
        uint32_t header;
        if (!read32(node, header)) return result;
        const auto link = uint16_t(header);
        if ((link & 3) == 3) return fail(Error::directory);
        if (header >> 16 == 1) break;
        if (link & 1) return fail(Error::missing);
        const uint32_t offset = link & 0xfc;
        node = (link & 2) ? node + offset : offset;
    }

    // The NI directory stores the length including its four-byte CRC trailer.
    // .text+d3e2c subtracts 4 before computing both the CRC offset and coverage.
    uint32_t storedLength, version;
    if (!read32(node + 4, storedLength)) return result;
    if (storedLength < 12 || storedLength > 4 * (2 + maxPairs) || (storedLength & 3))
        return fail(Error::size);
    const uint32_t length = storedLength - 4;
    if (node > addressLimit - storedLength - 8) return fail(Error::bounds);
    if (!read32(node + 8, version, true)) return result;
    if (version != 1) return fail(Error::version);
    uint16_t seen[maxPairs]{};
    for (unsigned i = 0; i < length / 4 - 1; ++i) {
        uint32_t pair;
        if (!read32(node + 12 + i * 4, pair, true)) return result;
        const uint16_t tag = uint16_t(pair >> 16);
        for (unsigned j = 0; j < i; ++j)
            if (seen[j] == tag) return fail(Error::duplicate);
        seen[i] = tag;
        const int index = Table::index(tag);
        if (index < 0) continue; // Unknown tags participate in CRC but are never returned.
        candidate.fields[index] = uint16_t(pair);
        candidate.present |= 1u << index;
    }
    uint32_t expected;
    if (!read32(node + 8 + length, expected)) return result;
    if (expected != candidate.crc) return fail(Error::checksum);
    if (!candidate.has(1)) return fail(Error::incomplete);
    result.error = Error::none;
    result.table = candidate;
    return result;
}
} // namespace topaz::inventory
