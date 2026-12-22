#pragma once

#include <stdint.h>
#include <stddef.h>

// NI-SCOPE MX 26.8.0f236, libnihsdru (ELF virtual addresses 0x155ce0,
// 0x155d30, 0x155be0). Only the exact PXIe-5160 2CH main image is eligible.
// None of the header words are part of the FPGA data stream.
enum {
    PXIeTopazHeaderBytes = 36,
    PXIeTopazPayloadBytes = 0x005a6f08,
    PXIeTopazSignature = 0x4f68696f,
    PXIeTopazBuild = 0x21031610
};

static inline uint32_t pxieReadBE32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

static inline int pxieIsTopazHeader(const uint8_t *bytes, size_t size) {
    const uint32_t expected[9] = {
        0xdfc00006, PXIeTopazHeaderBytes, PXIeTopazPayloadBytes, PXIeTopazSignature,
        0xdfc00001, 1, 0x00020000, PXIeTopazBuild, 0x00000200
    };
    if (!bytes || size != PXIeTopazHeaderBytes + PXIeTopazPayloadBytes) return 0;
    for (unsigned i = 0; i != 9; ++i)
        if (pxieReadBE32(bytes + i * 4) != expected[i]) return 0;
    return 1;
}

// The x86 driver reads each unmodified 4-byte payload group as a little
// endian value. Keep the conversion explicit even on little endian hosts.
static inline uint32_t pxieTopazWord(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
