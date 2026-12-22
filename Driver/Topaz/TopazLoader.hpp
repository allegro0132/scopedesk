#pragma once

#include "../InterfaceID.hpp"
#include "../../Shared/Headers/TopazFormat.h"

// Stand-alone protocol for the cold start of the 76d0 2CH variant. See
// docs/fpga.md for how the offsets and time units were established.
// No address or register value is accepted from a user client.
namespace topaz {
enum class Register : uint32_t {
    start = 0x440, control = 0x444, status = 0x448, length = 0x458, data = 0x460,
    window = 0x680, command = 0x688, mailbox = 0x68c,
    signature = 0x20000, info14 = 0x20014, info18 = 0x20018
};

enum class Stage : uint32_t {
    preflight, handshakeBefore, waitReady, transfer, waitDone, handshakeAfter,
    verify, readInfo, complete
};

enum class Failure : uint32_t {
    none, image, wrongCard, busy, decode, identity, notCold, readFailed,
    commandTimeout, handshakeTimeout, readyTimeout, transferTimeout, doneTimeout,
    wrongSignature, restore
};

struct Report {
    Stage stage = Stage::preflight;
    Failure failure = Failure::none;
    uint32_t words = 0, drains = 0;
    uint32_t command = 0, before = 0, after = 0, status = 0, signature = 0;
    uint32_t info14 = 0, info18 = 0, finalStatus = 0xffffffff;
    bool restored = false;
    bool ok() const { return stage == Stage::complete && failure == Failure::none && restored; }
};

static_assert(PXIeTopazPayloadBytes % 4 == 0, "Only word-aligned Topaz images supported");

inline bool cold(const pxie::InterfaceID &id)
{
    return id.status == pxie::IDStatus::matched && id.signature == pxie::chipID &&
           id.subsystem == pxie::twoChannel && id.core == 0x50489030 &&
           id.ioPort == 0x02090004 && id.dmaBase == 0x2000 &&
           id.fpga == pxie::FPGAProbe::doneClear && id.configStatus == 1;
}

namespace detail {
template<class Bus>
class Sequence {
    Bus &io;
    Report &r;
    using R = Register;

    bool fail(Failure why) { r.failure = why; return false; }

    bool read(R reg, uint32_t &value) {
        value = io.read(reg);
        return value != 0xffffffff || fail(Failure::readFailed);
    }

    bool handshake(uint32_t data, uint32_t mask, uint32_t expected, uint32_t &reply) {
        io.write(R::mailbox, data);
        io.write(R::command, 0x201);
        const uint64_t start = io.nowUS();
        // Repeat only the status query, never the change of state.
        for (;;) {
            io.write(R::command, 0x202);
            const uint64_t query = io.nowUS();
            for (;;) {
                if (!read(R::command, r.command)) return false;
                if (r.command & 4) break;
                if (io.nowUS() - query >= 1000000) return fail(Failure::commandTimeout);
                if (io.nowUS() - start >= 5000000) return fail(Failure::handshakeTimeout);
                io.pause();
            }
            if (!read(R::mailbox, reply)) return false;
            if ((reply & mask) == expected) return true;
            if (io.nowUS() - start >= 5000000) return fail(Failure::handshakeTimeout);
            io.pause();
        }
    }

    bool waitFor(uint32_t mask, Failure timeout) {
        const uint64_t start = io.nowUS();
        for (;;) {
            if (!read(R::status, r.status)) return false;
            if (r.status & mask) return true;
            if (io.nowUS() - start >= 10000000) return fail(timeout);
            io.pause();
        }
    }

public:
    Sequence(Bus &b, Report &out) : io(b), r(out) {}
    void execute(const uint8_t *payload) {
        r.stage = Stage::handshakeBefore;
        if (!handshake(1, 0xd1, 1, r.before)) return;
        // Fresh CHInCh configuration map: the zero-initialized 0x444 cache
        // is marked dirty by its constructor. Both later writes are forced.
        r.stage = Stage::waitReady;
        io.write(R::control, 0);
        io.write(R::length, PXIeTopazPayloadBytes);
        io.write(R::start, 1);
        if (!waitFor(4, Failure::readyTimeout)) return;

        r.stage = Stage::transfer;
        const uint64_t start = io.nowUS();
        for (uint32_t pos = 0; pos < PXIeTopazPayloadBytes; pos += 4) {
            io.write(R::data, pxieTopazWord(payload + pos));
            ++r.words;
            if ((pos & 31) == 0) { // after the first word, then every eight
                ++r.drains;
                if (!read(R::status, r.status)) return;
                // Additional local bound on a stalled host, not a device timeout.
                if (io.nowUS() - start >= 60000000) {
                    fail(Failure::transferTimeout);
                    return;
                }
            }
        }
        r.stage = Stage::waitDone;
        if (!waitFor(0x20, Failure::doneTimeout)) return;
        r.stage = Stage::handshakeAfter;
        if (!handshake(6, 0xf1, 0xf0, r.after)) return;
        r.stage = Stage::verify;
        io.write(R::window, 0x00100200);
        if (!read(R::signature, r.signature)) return;
        if (r.signature != PXIeTopazSignature) {
            fail(Failure::wrongSignature);
            return;
        }
        r.stage = Stage::readInfo;
        if (!read(R::info14, r.info14) || !read(R::info18, r.info18)) return;
        // The transfer status may change after the completion handshake.
        // Record it separately before disabling memory space.
        if (!read(R::status, r.finalStatus)) return;
        r.stage = Stage::complete;
    }
};
} // namespace detail

// Trusted input comes only from the checked, code-signed read-only image
// section. The PCI adapter checks the current registry ID and PCI resources
// immediately before this function. The default DEXT has no such adapter.
template<class PCI, class Bus>
Report configure(PCI *pci, uint8_t bar, Bus &io, const uint8_t *image, size_t size)
{
    Report out{};
    if (!pxieIsTopazHeader(image, size)) {
        out.failure = Failure::image;
        return out;
    }
    uint16_t original = 0xffff;
    pci->ConfigurationRead16(4, &original);
    if (original != 0) {
        out.failure = Failure::busy;
        return out;
    }
    pci->ConfigurationWrite16(4, 2); // memory space only, no bus mastering
    uint16_t enabled = 0xffff;
    pci->ConfigurationRead16(4, &enabled);
    if (enabled != 2) {
        out.failure = Failure::decode;
    } else {
        // MSE is already set, so identify will never toggle PCI command.
        const auto id = pxie::identify<true>(pci, bar, enabled);
        out.status = id.configStatus;
        out.signature = id.fpgaSignature;
        if (id.status != pxie::IDStatus::matched ||
            id.fpga == pxie::FPGAProbe::unexpectedGeometry) {
            out.failure = Failure::identity;
        } else if (!cold(id)) {
            out.failure = Failure::notCold;
        } else {
            detail::Sequence<Bus>(io, out).execute(image + PXIeTopazHeaderBytes);
        }
    }
    pci->ConfigurationWrite16(4, original);
    uint16_t restored = 0xffff;
    pci->ConfigurationRead16(4, &restored);
    out.restored = restored == original;
    if (!out.restored && out.failure == Failure::none) out.failure = Failure::restore;
    return out;
}
} // namespace topaz
