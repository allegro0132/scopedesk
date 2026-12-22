#include "../Driver/Topaz/TopazCapabilities.hpp"
#include <cassert>
#include <cstdio>
#include <array>
#include <limits>
using namespace topaz::inventory;

#include "capability_fixture.hpp"

int main() {
    uint16_t check = 0;
    for (uint8_t ch : std::array<uint8_t, 9>{'1','2','3','4','5','6','7','8','9'})
        check = updateCRC(check, ch);
    assert(check == 0xbb3d);
    Fixture f;
    auto parsed = readCapabilities(f);
    assert(parsed.error == Error::none && parsed.nodes == 3 && parsed.reads == 52);
    assert(parsed.table.crc == 0x299b);
    // Independently bounded recorded-length fixture. No following word is
    // available. Reading the first word of the next node would be an error.
    struct Exact {
        Fixture source;
        bool readByte(uint32_t pos, uint8_t &v) {
            static constexpr uint8_t node[] = {
                1,0,1,0, 24,0,0,0, 1,0,0,0, 2,0,1,0, 0,0,64,0,
                205,171,19,1, 136,136,136,136, 155,41,0,0};
            if (pos < 0x80) return source.readByte(pos, v);
            assert(pos < 0x80 + sizeof(node));
            v = node[pos - 0x80];
            return true;
        }
    } exact;
    auto bounded = readCapabilities(exact);
    assert(bounded.error == Error::none && bounded.table.crc == 0x299b);
    uint16_t v = 0;
    assert(parsed.table.get(1, v) && v == 2);
    assert(parsed.table.get(0x40, v) && v == 0);
    assert(parsed.table.get(0x113, v) && v == 0xabcd);
    assert(!parsed.table.get(0x46, v) && !parsed.table.has(0x8888));
    f.le32(0x18, 0);
    auto direct = readCapabilities(f);
    assert(direct.error == Error::none && direct.nodes == 1 && direct.table.crc == parsed.table.crc);

    unsigned failures = 0;
    auto reject = [&](Fixture &src, Error reason) {
        auto result = readCapabilities(src);
        assert(result.error == reason && result.table.present == 0 && result.table.crc == 0);
        for (uint16_t field : result.table.fields) assert(!field);
        assert(result.reads <= 12 + 4 * maxNodes + 4 + (maxPairs + 1) * 4 + 4);
        ++failures;
    };
    auto bad = [&](unsigned pos, unsigned word, Error reason) {
        Fixture src;
        src.le32(pos, word);
        reject(src, reason);
    };
    for (unsigned i = 1; i <= parsed.reads; ++i) {
        Fixture src;
        src.errorAt = i;
        reject(src, Error::io);
        assert(src.reads == i);
    }
    bad(0x0c, 0, Error::selection);
    bad(0x0c, ~0u, Error::bounds);
    bad(0x18, 2, Error::selection);
    bad(0x14, 0, Error::missing);
    bad(0x14, 0x18, Error::directory);
    bad(0x14, 0x81, Error::bounds);
    bad(0x14, 0x10000, Error::bounds);
    bad(0x40, 0x20003, Error::directory);
    bad(0x40, 0x20001, Error::missing);
    bad(0x60, 0x20040, Error::loop);
    bad(0x60, 0x20002, Error::loop);
    bad(0x84, 6, Error::size);
    bad(0x84, 9, Error::size);
    bad(0x84, 20, Error::checksum);
    bad(0x84, ~0u, Error::size);
    bad(0x88, 2, Error::version);
    bad(0x90, 0x00010042, Error::duplicate);
    bad(0x94, 0x0113abce, Error::checksum);
    bad(0x9c, 0x10000, Error::checksum);
    Fixture missing;
    missing.le32(0x8c, 0x77770000);
    missing.crc(20);
    reject(missing, Error::incomplete);
    Fixture deep;
    for (unsigned i = 0; i < maxNodes; ++i) deep.le32(0x40 + 4 * i, 0x20006);
    reject(deep, Error::depth);
    Fixture overflow;
    overflow.le32(0x14, 0xfff0);
    overflow.le32(0xfff0, 0x10000);
    overflow.le32(0xfff4, 20);
    reject(overflow, Error::bounds);
    Fixture longest;
    longest.le32(0x84, 8 + 4 * maxPairs);
    for (unsigned i = 0; i < maxPairs; ++i) longest.le32(0x8c + 4 * i, ((i + 1) << 16) | i);
    longest.crc(4 + 4 * maxPairs);
    assert(readCapabilities(longest).error == Error::none);
    // v8 observed four directory nodes and a 116-byte length field. The
    // corrected parser must stop at byte 148 inclusive of the CRC.
    Fixture measured;
    measured.le32(0x60, 0x40070);
    measured.le32(0x70, 0x40080);
    measured.le32(0x84, 116);
    for (unsigned i = 0; i < 27; ++i) measured.le32(0x8c + 4 * i, ((i + 1) << 16) | i);
    measured.crc(112);
    measured.errorAt = 149;
    auto checkLength = readCapabilities(measured);
    assert(checkLength.error == Error::none && checkLength.reads == 148);
    std::printf("Topaz capability node: 5 valid layouts, %u rejection cases passed offline\n", failures);
}
