#include "survey_port.hpp"

int main() {
    unsigned tests = 0;
    auto check = [&](Port &p, Failure error) {
        auto old = p.regs;
        const auto s = p.run();
        assert(s.error == error && s.succeeded() == (error == Failure::none));
        if (error != Failure::restoreSPI) assert(p.regs == old);
        if (error != Failure::busy && error != Failure::restorePCI) assert(p.command == 0);
        uint64_t out[PXIeSurveyCount]{};
        s.encode(out);
        assert((out[0] & 0xff) == unsigned(error) && out[0] >> 24 == s.caps.reads);
        if (s.succeeded()) {
            assert(out[PXIeSurveyStatus] == 32 && out[PXIeSurveyOhio] == 0x4f68696f);
            assert(out[PXIeSurveyVersions] == 2 && out[PXIeSurveyRAM] == 0);
            assert((out[PXIeSurveyValid] & 0xffff) == s.caps.table.crc);
        } else {
            assert(!(out[PXIeSurveyValid] & 0xffffffff) && out[PXIeSurveyVersions] == 0);
        }
        ++tests;
    };
    Port valid;
    check(valid, Failure::none);
    assert(valid.reads == 52);
    assert(valid.writes.empty());
    Port paged;
    paged.fixture.le32(0xc, 0x1010);
    paged.fixture.le32(0x1010, 1);
    check(paged, Failure::none);
    assert((paged.writes == std::vector<uint32_t>{0xe0, 0xe0}));
    for (unsigned pos : {0x0, 0x10ac, 0xc, 0x10, 0x1c, 0x448, 0x20000, 0xc0, 0xe0,
                         0x100, 0x584, 0x58c, 0x20010, 0x20100, 0x20e08, 0x20e14}) {
        Port bad;
        bad.badRead = pos;
        check(bad, pos == 0 || pos == 0x10ac ? Failure::identity :
              pos <= 0x1c || pos == 0x448 || pos == 0x20000 ? Failure::fpga : Failure::unavailable);
        assert(bad.writes.empty() && bad.reads == 0);
    }
    for (unsigned val : {0x2088u, 0x2f88u, 0x8087u, 0x8008u, 0x808fu + 256u, 0x20088u,
                         0x18090u, 0x10091u, 0xffffff88u}) {
        Port bad;
        bad.regs[0xc0] = val;
        check(bad, Failure::geometry);
        assert(bad.writes.empty() && bad.reads == 0);
    }
    for (unsigned i = 1; i <= 2; ++i) {
        Port bad;
        bad.fixture.le32(0xc, 0x1010);
        bad.fixture.le32(0x1010, 1);
        bad.failWrite = i;
        check(bad, Failure::table);
        assert(bad.reads == (i == 1 ? 4 : 8));
        assert(bad.regs.at(0xe0) == 0);
    }
    for (unsigned pos : {0x584, 0x58c, 0x100, 0xe0, 0xc0}) {
        Port changed;
        changed.regs.at(pos) ^= 1;
        check(changed, pos == 0x584 || pos == 0x58c ? Failure::mode : Failure::geometry);
        assert(!changed.reads && changed.writes.empty());
    }
    Port atEnd;
    atEnd.fixture.le32(0x14, 0x1080);
    for (unsigned j = 0; j < 32; ++j) atEnd.fixture.data[0x1080 + j] = atEnd.fixture.data[0x80 + j];
    atEnd.failWrite = 2;
    check(atEnd, Failure::restoreSPI);
    Port busy, decode, restore, mode, slow, cold, crc;
    busy.command = 4;
    decode.badDecode = true;
    restore.badRestore = true;
    mode.regs[0x58c] = 0x00060000;
    slow.interval = 500000;
    cold.regs[0x448] = 1;
    crc.fixture.data[0x94] ^= 8;
    check(busy, Failure::busy);
    check(decode, Failure::decode);
    check(restore, Failure::restorePCI);
    check(mode, Failure::mode);
    check(slow, Failure::table);
    check(cold, Failure::fpga);
    check(crc, Failure::table);
    assert(!cold.reads && cold.writes.empty() && mode.writes.empty() && slow.reads == 0);
    std::printf("Topaz survey: %u offline scenarios, only EEPROM page changes allowed\n", tests);
}
