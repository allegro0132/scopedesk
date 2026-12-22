#pragma once
struct Fixture {
    std::array<uint8_t, addressLimit> data{};
    uint32_t reads = 0;
    uint32_t errorAt = 0;
    bool readByte(uint32_t offset, uint8_t &v) {
        assert(offset < data.size());
        if (++reads == errorAt) return false;
        v = data[offset];
        return true;
    }
    void le32(uint32_t addr, uint32_t word) {
        for (unsigned i = 0; i < 4; i++) data.at(addr + i) = uint8_t(word >> (i * 8));
    }
    void crc(uint32_t n) {
        // Independent bit-serial, MSB-first implementation with reversed input
        // bit order and reflected 16-bit output.
        unsigned v = 0;
        for (unsigned i = 0; i < n; ++i) {
            for (unsigned bit = 0; bit < 8; ++bit) {
                bool carry = ((v >> 15) ^ (data.at(0x88 + i) >> bit)) & 1;
                v = (v << 1) & 0xffff;
                if (carry) v ^= 0x8005;
            }
        }
        unsigned reversed = 0;
        for (unsigned j = 0; j < 16; ++j) reversed |= ((v >> j) & 1) << (15 - j);
        le32(0x88 + n, reversed);
    }
    Fixture() {
        le32(0xc, 0x18);
        le32(0x18, 1);
        le32(0x10, 0x80);
        le32(0x14, 0x40);
        le32(0x40, 0x00020022); // relative +32
        le32(0x60, 0x00040080); // absolute
        le32(0x80, 0x00010001);
        le32(0x84, 24); // includes the 4-byte checksum trailer
        le32(0x88, 1);
        le32(0x8c, 0x00010002);
        le32(0x90, 0x00400000);
        le32(0x94, 0x0113abcd);
        le32(0x98, 0x88888888);
        crc(20);
    }
};

