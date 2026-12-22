#include "../Shared/Headers/CHInChLinks.h"
#include <algorithm>
#include <array>
#include <cassert>
#include <cstdio>
#include <vector>

static uint64_t getLE64(const uint8_t *p)
{
    uint64_t word = 0;
    for (int i = 7; i >= 0; --i) word = (word << 8) | p[i];
    return word;
}

static void checkLayout(unsigned bytes, unsigned count)
{
    const auto layout = pxieLinkLayout(bytes, count);
    const uint64_t start = 0x1'2345'6000;
    const unsigned per = bytes / 16 - 1;
    assert(layout.descriptorsPerLink == per);
    assert(layout.linkCount == (count + per - 1) / per);
    assert(layout.allocationBytes == uint64_t(layout.linkCount) * bytes);
    std::vector<pxie::Segment> data;
    uint64_t total = 0;
    for (unsigned i = 0; i < count; ++i) {
        data.push_back({0x2'0000'0001 + uint64_t(i) * 4096, (i % 4096) + 1});
        total += data.back().bytes;
    }
    std::vector<uint8_t> buffer(layout.allocationBytes + 1, 0xaa);
    assert(pxie::encodeFiniteLinks(buffer.data(), layout.allocationBytes, start, bytes,
                                   true, true, data.data(), count, total));
    assert(buffer.back() == 0xaa);
    uint64_t next = start;
    unsigned size = layout.firstLinkBytes, entry = 0;
    for (unsigned i = 0; i < layout.linkCount; ++i) {
        assert(next == start + i * bytes);
        auto block = &buffer[next - start];
        assert(size == 16 + std::min(per, count - entry) * 16);
        for (unsigned offset = 16; offset < size; offset += 16) {
            assert(getLE64(block + offset) == data[entry].bytes);
            assert(getLE64(block + offset + 8) == data[entry].address);
            ++entry;
        }
        for (unsigned offset = size; offset < bytes; ++offset) assert(block[offset] == 0);
        next = getLE64(block + 8);
        const auto word = getLE64(block);
        if (entry == count) {
            assert(i + 1 == layout.linkCount && next == 0 && word == (uint64_t(1) << 63));
        } else {
            assert(word == 16 + std::min(per, count - entry) * 16);
            size = unsigned(word);
        }
    }
    assert(entry == count);
}

int main()
{
    for (auto bytes : {32u, 64u, 128u, 256u, 512u})
        for (unsigned n = 1; n <= 130; ++n) checkLayout(bytes, n);
    for (auto bytes : {0u, 16u, 48u, 513u, 1024u}) assert(!pxieLinkLayout(bytes, 1).linkCount);
    assert(!pxieLinkLayout(512, 0).linkCount);
    assert(pxieLinkLayout(32, UINT32_MAX).allocationBytes == uint64_t(UINT32_MAX) * 32);

    using S = pxie::Segment;
    std::array<uint8_t, 32> raw{};
    S data{0x123456789abcdef0, 0x11223344};
    auto encode = [&](uint64_t addr, bool la, bool ma, S segment, uint64_t total, unsigned size = 32) {
        return pxie::encodeFiniteLinks(raw.data(), size, addr, 32, la, ma, &segment, 1, total);
    };
    assert(encode(0x1000, false, true, data, data.bytes));
    const std::array<uint8_t, 32> expected = {
        0, 0, 0, 0, 0, 0, 0, 0x80, 0, 0, 0, 0, 0, 0, 0, 0,
        0x44, 0x33, 0x22, 0x11, 0, 0, 0, 0, 0xf0, 0xde, 0xbc, 0x9a, 0x78, 0x56, 0x34, 0x12};
    assert(raw == expected);
    assert(!encode(0x1000, false, false, data, data.bytes));
    assert(!encode(0x1002, true, true, data, data.bytes));
    assert(!encode(0x1000, true, true, data, data.bytes, 31));
    assert(!encode(0x1000, true, true, data, data.bytes - 1));
    assert(!encode(0x1000, true, true, data, data.bytes + 1));
    assert(!encode(0x1000, true, true, S{0x3000, 0}, 0));
    assert(!encode(0x1000, true, true, S{0xfff, 2}, 2));
    assert(!encode(0x1000, true, true, S{0x101f, 2}, 2));
    assert(!encode(0x1000, true, true, S{UINT64_MAX, 2}, 2));
    assert(!encode(0x1000, true, false, S{UINT32_MAX, 2}, 2));
    assert(!encode(UINT64_MAX - 7, true, true, data, data.bytes));
    assert(!encode(UINT32_MAX - 7, false, true, data, data.bytes));
    assert(raw == expected);
    assert(encode(UINT64_MAX - 31, true, false, S{UINT32_MAX, 1}, 1));
    std::puts("CHInCh: 650 finite chains, byte order and rejected layouts passed");
}
