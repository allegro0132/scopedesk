#include "../Driver/Topaz/TopazLoader.hpp"
#include <cassert>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iterator>
#include <vector>

using R = topaz::Register;
using F = topaz::Failure;
using S = topaz::Stage;

constexpr size_t total = 5926700;
constexpr size_t words = 1481666;
enum class Fault {
    none, busy, decode, restore, wrongIdentity, wrongGeometry, alreadyDone, wrongState,
    command, before, ready, disconnect, slowTransfer, done, after, wrongSignature, info, lost, finalRead
};

// A strict independent model of the observed sequence. Unexpected access,
// order, width, address, value, or further access after a failure is fatal.
struct Target {
    const std::vector<uint8_t> &cfg;
    Fault fault;
    uint64_t time = 0;
    uint16_t pci = 0;
    unsigned configWrites = 0, idReads = 0, writes = 0, dataWords = 0;
    unsigned flushes = 0, query = 0, replies = 0, ready = 0, done = 0;
    enum State {
        armed, cmd, issueRead, poll, reply, control, length, start, awaitReady,
        stream, fence, awaitDone, finish, window, verify, firstInfo, secondInfo, finalRead, finished
    } state = armed;
    bool post = false;
    explicit Target(const std::vector<uint8_t> &data, Fault f = Fault::none) : cfg(data), fault(f) {
        if (fault == Fault::busy) pci = 4;
    }

    void ConfigurationRead16(unsigned offset, uint16_t *dst) {
        assert(offset == 4);
        *dst = pci;
    }
    void ConfigurationWrite16(unsigned offset, uint16_t value) {
        assert(offset == 4 && configWrites < 2 && value == (configWrites ? 0 : 2));
        if ((!configWrites && fault != Fault::decode) || (configWrites && fault != Fault::restore))
            pci = value;
        ++configWrites;
    }
    void MemoryRead32(unsigned index, unsigned offset, uint32_t *dst) {
        assert(index == 7 && pci == 2 && state == armed);
        constexpr unsigned addresses[] = {0, 0x10ac, 12, 16, 28, 0x448, 0x20000};
        const uint32_t values[] = {
            0xc0107ad0, fault == Fault::wrongIdentity ? 0x76d11093u : 0x76d01093u,
            0x50489030, 0x02090004, fault == Fault::wrongGeometry ? 0x3000u : 0x2000u,
            fault == Fault::alreadyDone ? 0x20u : fault == Fault::wrongState ? 4u : 1u, 0x4f68696f
        };
        assert(idReads < 7 && offset == addresses[idReads]);
        *dst = values[idReads++];
    }

    uint64_t nowUS() const { return time; }
    void pause() { time += 100000; }
    void write(R address, uint32_t value) {
        assert(pci == 2 && idReads == 6);
        ++writes;
        unsigned a = static_cast<unsigned>(address);
        switch (state) {
        case armed: case finish:
            post = state == finish;
            assert(a == 0x68c && value == (post ? 6 : 1));
            replies = 0;
            state = cmd;
            break;
        case cmd:
            assert(a == 0x688 && value == 0x201);
            state = issueRead;
            break;
        case issueRead:
            assert(a == 0x688 && value == 0x202);
            state = poll;
            query = 0;
            break;
        case control: assert(a == 0x444 && value == 0); state = length; break;
        case length: assert(a == 0x458 && value == 5926664); state = start; break;
        case start: assert(a == 0x440 && value == 1); state = awaitReady; break;
        case stream: {
            assert(a == 0x460 && dataWords < words);
            // Independently reconstruct the original file bytes from each write.
            for (unsigned n = 0; n < 4; ++n) {
                assert(uint8_t(value >> (8 * n)) == cfg[36 + 4 * dataWords + n]);
            }
            if (dataWords % 8 == 0) state = fence;
            ++dataWords;
            if (dataWords == words) state = awaitDone;
            break;
        }
        case window:
            assert(a == 0x680 && value == 0x100200);
            state = verify;
            break;
        default: assert(false);
        }
    }
    uint32_t read(R address) {
        assert(pci == 2);
        unsigned a = static_cast<unsigned>(address);
        switch (state) {
        case poll:
            assert(a == 0x688);
            if (fault == Fault::command || query++ == 0) return 0x202;
            state = reply;
            return 0x204;
        case reply:
            assert(a == 0x68c);
            if (fault == (post ? Fault::after : Fault::before) || replies++ == 0) {
                state = issueRead;
                return 0;
            }
            state = post ? window : control;
            return post ? 0xfe : 0x2f; // exercise don't-care bits in both masks
        case awaitReady:
            assert(a == 0x448);
            if (fault == Fault::ready || ready++ == 0) return 1;
            state = stream;
            return 4;
        case fence:
            assert(a == 0x448 && dataWords == 1 + flushes * 8);
            ++flushes;
            if (fault == Fault::disconnect && flushes == 2) return 0xffffffff;
            if (fault == Fault::slowTransfer) time += 61000000;
            state = stream;
            return 4;
        case awaitDone:
            assert(a == 0x448 && flushes == 185209);
            if (fault == Fault::done || done++ == 0) return 4;
            state = finish;
            return 0x21;
        case verify:
            assert(a == 0x20000);
            state = firstInfo;
            return fault == Fault::wrongSignature ? 0x12345678 : 0x4f68696f;
        case firstInfo:
            assert(a == 0x20014);
            state = secondInfo;
            return fault == Fault::info ? 0xffffffff : 0x01234567;
        case secondInfo:
            assert(a == 0x20018);
            state = finalRead;
            return 0x89abcdef;
        case finalRead:
            assert(a == 0x448);
            state = finished;
            return fault == Fault::lost ? 1 : (fault == Fault::finalRead ? 0xffffffff : 0x20);
        default: assert(false); return 0xffffffff;
        }
    }

    void check(F reason, S stage = S::preflight) {
        const auto result = topaz::configure(this, 7, *this, cfg.data(), cfg.size());
        assert(result.ok() == (reason == F::none));
        assert(result.failure == reason && result.stage == stage);
        assert(result.words == dataWords && result.drains == flushes);
        if (stage == S::preflight) assert(writes == 0);
        if (reason == F::busy || reason == F::image) {
            assert(configWrites == 0 && idReads == 0);
        } else {
            assert(configWrites == 2 && result.restored == (fault != Fault::restore));
            if (fault != Fault::restore) assert(pci == 0);
        }
        if (stage == S::complete) {
            assert(dataWords == words && flushes == 185209 && writes == words + 12);
            assert(state == finished && result.signature == 0x4f68696f && result.status == 0x21);
            assert(result.info14 == 0x01234567 && result.info18 == 0x89abcdef);
            assert(result.finalStatus == (fault == Fault::lost ? 1 : 0x20));
        }
        if (reason == F::readFailed && stage == S::transfer) assert(dataWords == 9);
        if (reason == F::wrongSignature) assert(state == firstInfo);
        if (reason == F::commandTimeout) assert(time == 1000000);
        if (reason == F::handshakeTimeout) assert(time >= 5000000 && time < 16000000);
        if (reason == F::readyTimeout || reason == F::doneTimeout)
            assert(time >= 10000000 && time < 12000000);
    }
};

int main(int argc, char **argv) {
    std::vector<uint8_t> cfg;
    if (argc == 2) {
        std::ifstream stream(argv[1], std::ios::binary);
        assert(stream.good());
        cfg.assign(std::istreambuf_iterator<char>(stream), {});
    } else {
        assert(argc == 1);
        cfg.resize(total);
        const uint32_t expected[] = {0xdfc00006, 36, 5926664, 0x4f68696f, 0xdfc00001, 1,
                                     0x20000, 0x21031610, 0x200};
        for (size_t n = 0; n < 36; ++n)
            cfg[n] = uint8_t(expected[n/4] >> (24 - 8 * (n % 4)));
        for (size_t n = 36; n < total; ++n) cfg[n] = uint8_t((n*37) ^ (n>>13));
    }
    assert(cfg.size() == total);
    Target(cfg).check(F::none, S::complete);
    Target(cfg, Fault::busy).check(F::busy);
    Target(cfg, Fault::decode).check(F::decode);
    Target(cfg, Fault::restore).check(F::restore, S::complete);
    Target(cfg, Fault::wrongIdentity).check(F::identity);
    Target(cfg, Fault::wrongGeometry).check(F::identity);
    Target(cfg, Fault::alreadyDone).check(F::notCold);
    Target(cfg, Fault::wrongState).check(F::notCold);
    Target(cfg, Fault::command).check(F::commandTimeout, S::handshakeBefore);
    Target(cfg, Fault::before).check(F::handshakeTimeout, S::handshakeBefore);
    Target(cfg, Fault::ready).check(F::readyTimeout, S::waitReady);
    Target(cfg, Fault::disconnect).check(F::readFailed, S::transfer);
    Target(cfg, Fault::slowTransfer).check(F::transferTimeout, S::transfer);
    Target(cfg, Fault::done).check(F::doneTimeout, S::waitDone);
    Target(cfg, Fault::after).check(F::handshakeTimeout, S::handshakeAfter);
    Target(cfg, Fault::wrongSignature).check(F::wrongSignature, S::verify);
    Target(cfg, Fault::info).check(F::readFailed, S::readInfo);
    Target(cfg, Fault::lost).check(F::none, S::complete);
    Target(cfg, Fault::finalRead).check(F::readFailed, S::readInfo);
    for (size_t n = 0; n < 36; ++n) {
        cfg[n] ^= 1;
        Target(cfg).check(F::image);
        cfg[n] ^= 1;
    }
    cfg.pop_back();
    Target(cfg).check(F::image);
    std::printf("Topaz: 56 scenarios with %s input, %zu words and 185209 drains verified offline\n",
                argc == 2 ? "file" : "synthetic", words);
}
