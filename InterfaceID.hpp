#pragma once

#include <stdint.h>

namespace pxie {
// Public CHInCh identification fields, NI X Series DDK manual chapter 6.
// Only the signature can establish whether the second field is meaningful.
// No other X Series registers or acquisition semantics are assumed.
constexpr uint32_t chipID = 0xc0107ad0;
constexpr uint32_t twoChannel = 0x76d01093;

enum class IDStatus : uint32_t {
    disabled, matched, ineligible, busy, decodeFailed,
    unavailable, unknownChip, wrongSubsystem, restoreFailed
};

enum class FPGAProbe : uint32_t {
    disabled, doneClear, matched, unreadable, wrongSignature, unexpectedGeometry
};

struct InterfaceID {
    IDStatus status = IDStatus::disabled;
    uint32_t signature = 0;
    uint32_t subsystem = 0;
    uint32_t core = 0;
    uint32_t ioPort = 0;
    uint32_t dmaBase = 0;
    FPGAProbe fpga = FPGAProbe::disabled;
    uint32_t configStatus = 0;
    uint32_t fpgaSignature = 0;
};

// ni-scope-daqmx-dkms 26.8.0f236: tSMCCHInChFPGADownloader polls
// 0x448 for mask 0x20 after the final payload word. tTopazMacroPrimitive
// checks the Ohio register at 0x20000. Avoid the FPGA aperture entirely
// unless the two-card identification and the completion test succeeded.
template<class PCI>
void inspectFPGA(PCI *pci, uint8_t index, InterfaceID &result)
{
    if (result.status != IDStatus::matched || result.core != 0x50489030 ||
        result.ioPort != 0x02090004 || result.dmaBase != 0x2000) {
        result.fpga = FPGAProbe::unexpectedGeometry;
        return;
    }
    result.configStatus = 0xffffffff;
    pci->MemoryRead32(index, 0x448, &result.configStatus);
    if (result.configStatus == 0xffffffff) {
        result.fpga = FPGAProbe::unreadable;
    } else if (!(result.configStatus & 0x20)) {
        result.fpga = FPGAProbe::doneClear;
    } else {
        result.fpgaSignature = 0xffffffff;
        pci->MemoryRead32(index, 0x20000, &result.fpgaSignature);
        if (result.fpgaSignature == 0xffffffff || !result.fpgaSignature)
            result.fpga = FPGAProbe::unreadable;
        else
            result.fpga = result.fpgaSignature == 0x4f68696f ? FPGAProbe::matched
                                                           : FPGAProbe::wrongSignature;
    }
}

// The caller has already checked the PCI IDs, revision, BAR type, size, link,
// and registry entry. Use 16-bit accesses to avoid acknowledging PCI status.
// Keep this experiment separate from the normal configuration-only build.
template<bool readFPGA = false, class PCI>
InterfaceID identify(PCI *pci, uint8_t index, uint16_t original)
{
    constexpr uint16_t commandRegister = 4, memorySpace = 2, busLead = 4;
    InterfaceID result{};
    if (original == 0xffff || (original & busLead)) {
        result.status = IDStatus::busy;
        return result;
    }
    const uint16_t enabled = original | memorySpace;
    if (original != enabled) pci->ConfigurationWrite16(commandRegister, enabled);
    uint16_t observed = 0xffff;
    pci->ConfigurationRead16(commandRegister, &observed);
    if (observed != enabled) {
        result.status = IDStatus::decodeFailed;
    } else {
        pci->MemoryRead32(index, 0, &result.signature);
        if (result.signature == 0xffffffff || !result.signature) {
            result.status = IDStatus::unavailable;
        } else if (result.signature != chipID) {
            result.status = IDStatus::unknownChip;
        } else {
            pci->MemoryRead32(index, 0x10ac, &result.subsystem);
            result.status = result.subsystem == twoChannel ? IDStatus::matched
                                                           : IDStatus::wrongSubsystem;
            if (result.status == IDStatus::matched) {
                // InCh core and DMA resources (NI/Ettus nib310rio.c, inch_init),
                // and IO port resource descriptor (NI X Series DDK, chapter 6).
                // Never use the returned offset to access channel registers.
                pci->MemoryRead32(index, 0x0c, &result.core);
                pci->MemoryRead32(index, 0x10, &result.ioPort);
                pci->MemoryRead32(index, 0x1c, &result.dmaBase);
                if constexpr (readFPGA) inspectFPGA(pci, index, result);
            }
        }
    }
    if (original != enabled) {
        pci->ConfigurationWrite16(commandRegister, original);
        pci->ConfigurationRead16(commandRegister, &observed);
        if (observed != original) result.status = IDStatus::restoreFailed;
    }
    return result;
}
} // namespace pxie
