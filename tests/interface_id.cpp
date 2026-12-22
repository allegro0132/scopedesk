#include "../Driver/InterfaceID.hpp"
#include <cassert>
#include <cstdio>

struct Device {
    uint16_t command = 0x400;
    uint32_t signature = pxie::chipID;
    uint32_t subsystem = pxie::twoChannel;
    unsigned reads = 0, writes = 0;
    bool failEnable = false, failRestore = false;
    uint32_t core = 0x50489030, io = 0x02090004, dma = 0x2000;
    uint32_t config = 0x24, ohio = 0x4f68696f;

    void ConfigurationWrite16(unsigned offset, uint16_t value) {
        assert(offset == 4 && !(value & 4));
        assert(value == (writes == 0 ? 0x402 : 0x400));
        ++writes;
        if (!(failEnable && writes == 1) && !(failRestore && writes == 2))
            command = value;
    }
    void ConfigurationRead16(unsigned offset, uint16_t *value) {
        assert(offset == 4);
        *value = command;
    }
    void MemoryRead32(uint8_t index, unsigned offset, uint32_t *value) {
        assert(index == 3 && command == 0x402);
        const unsigned offsets[] = {0, 0x10ac, 0x0c, 0x10, 0x1c, 0x448, 0x20000};
        const uint32_t values[] = {signature, subsystem, core, io, dma, config, ohio};
        assert(reads < 7 && offset == offsets[reads]);
        *value = values[reads++];
    }
    template<bool checkFPGA = false>
    void check(pxie::IDStatus expected, unsigned expectedReads, unsigned expectedWrites,
               pxie::FPGAProbe expectedFPGA = pxie::FPGAProbe::disabled) {
        auto before = command;
        auto result = pxie::identify<checkFPGA>(this, 3, command);
        assert(result.status == expected && reads == expectedReads && writes == expectedWrites);
        assert(result.signature == (reads > 0 ? signature : 0));
        assert(result.subsystem == (reads > 1 ? subsystem : 0));
        assert(result.core == (reads >= 5 ? core : 0));
        assert(result.ioPort == (reads >= 5 ? io : 0));
        assert(result.dmaBase == (reads >= 5 ? dma : 0));
        assert(result.fpga == expectedFPGA);
        assert(result.configStatus == (reads >= 6 ? config : 0));
        assert(result.fpgaSignature == (reads >= 7 ? ohio : 0));
        if (!failRestore) assert(command == before);
    }
};

int main() {
    using S = pxie::IDStatus;
    Device{}.check(S::matched, 5, 2);
    Device{0x402}.check(S::matched, 5, 0);
    Device{0x404}.check(S::busy, 0, 0);
    Device{0xffff}.check(S::busy, 0, 0);
    Device{0x400, 0}.check(S::unavailable, 1, 2);
    Device{0x400, 0xffffffff}.check(S::unavailable, 1, 2);
    Device{0x400, 0xc0107ad1}.check(S::unknownChip, 1, 2);
    Device{0x400, pxie::chipID, 0x76d11093}.check(S::wrongSubsystem, 2, 2);
    Device enable; enable.failEnable = true; enable.check(S::decodeFailed, 0, 2);
    Device restore; restore.failRestore = true; restore.check(S::restoreFailed, 5, 2);
    using F = pxie::FPGAProbe;
    Device{}.check<true>(S::matched, 7, 2, F::matched);
    Device{0x402}.check<true>(S::matched, 7, 0, F::matched);
    Device{0x404}.check<true>(S::busy, 0, 0);
    Device{0x400, pxie::chipID, 0x76d11093}.check<true>(S::wrongSubsystem, 2, 2);
    Device badCore; badCore.core ^= 1; badCore.check<true>(S::matched, 5, 2, F::unexpectedGeometry);
    Device badIO; badIO.io ^= 1; badIO.check<true>(S::matched, 5, 2, F::unexpectedGeometry);
    Device badDMA; badDMA.dma ^= 1; badDMA.check<true>(S::matched, 5, 2, F::unexpectedGeometry);
    Device badStatus; badStatus.config = ~0u; badStatus.check<true>(S::matched, 6, 2, F::unreadable);
    Device idle; idle.config = 0; idle.check<true>(S::matched, 6, 2, F::doneClear);
    Device ready; ready.config = 4; ready.check<true>(S::matched, 6, 2, F::doneClear);
    Device wrong; wrong.ohio ^= 1; wrong.check<true>(S::matched, 7, 2, F::wrongSignature);
    Device missing; missing.ohio = 0; missing.check<true>(S::matched, 7, 2, F::unreadable);
    Device invalid; invalid.ohio = ~0u; invalid.check<true>(S::matched, 7, 2, F::unreadable);
    Device failed; failed.failRestore = true; failed.check<true>(S::restoreFailed, 7, 2, F::matched);
    std::puts("Interface ID: 24 checks passed");
}
