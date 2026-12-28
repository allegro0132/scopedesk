#pragma once
#include "../InterfaceID.hpp"

namespace topaz {
struct Slot {
    uint64_t entry;
    uint32_t address;
    bool enabled;
};
struct Pair {
    Slot a, b;
    constexpr bool allow(uint64_t entry, uint32_t address) const {
        return a.entry && b.entry && a.entry != b.entry && a.address != b.address &&
               ((a.enabled && entry == a.entry && address == a.address) ||
                (b.enabled && entry == b.entry && address == b.address));
    }
};

// Entry IDs are valid only for the lifetime of the PCI service. The default
// policy pins them exactly. The opt-in local chassis build can rebind a new
// entry only with a matching endpoint GUID AND the original PCI address.
// Keep the current entry (not the build ID) in every acquisition lease.
struct Attachment {
    uint64_t entry = 0;
    uint8_t port = 0;

    constexpr bool isA() const { return entry && port == 2; }
    constexpr bool isB() const { return entry && port == 3; }
    template <class Table>
    constexpr bool matches(const Table &table, uint64_t current, uint32_t address) const {
        return table.matches(*this,current,address);
    }
    constexpr bool matches(const Pair &pair, uint64_t current, uint32_t address) const {
        return current == entry && ((isA() && pair.a.enabled && address == pair.a.address) ||
                                    (isB() && pair.b.enabled && address == pair.b.address));
    }
};

enum class Policy { exact, chassis };

constexpr Attachment attach(const Pair &pair, uint64_t id, uint32_t address, Policy policy, bool sameChassis)
{
    if (!id || !pair.a.entry || !pair.b.entry || pair.a.entry == pair.b.entry ||
        !pair.a.address || !pair.b.address || pair.a.address == pair.b.address) return {};
    if (policy == Policy::exact) {
        if (!pair.allow(id, address)) return {};
    } else if (policy != Policy::chassis || !sameChassis) return {};
    // A collision with the other slot's original ID is ambiguous.
    if (pair.a.enabled && address == pair.a.address && id != pair.b.entry) return {id, 2};
    if (pair.b.enabled && address == pair.b.address && id != pair.a.entry) return {id, 3};
    return {};
}

// Serialize all opens and reads with the one-shot transfer for a PCI function.
// Reject concurrent calls immediately instead of waiting on a DEXT queue.
struct Lock {
    uint32_t *flag;
    explicit Lock(uint32_t &busy)
        : flag(__atomic_exchange_n(&busy, 1u, __ATOMIC_ACQUIRE) ? nullptr : &busy) {}
    ~Lock() { if (flag) __atomic_store_n(flag, 0u, __ATOMIC_RELEASE); }
    Lock(const Lock &) = delete;
    Lock &operator=(const Lock &) = delete;
};

struct Check {
    pxie::FPGAProbe verdict = pxie::FPGAProbe::unreadable;
    uint32_t status = 0xffffffff, signature = 0;
    bool restored = false;
};

// No BAR write interface is needed for this path. An earlier, successful
// configuration on the same attached service is required by the caller.
template<class PCI>
Check recheck(PCI *pci, uint8_t bar)
{
    Check result{};
    uint16_t original = 0xffff, enabled = 0xffff, restored = 0xffff;
    pci->ConfigurationRead16(4, &original);
    if (original != 0) return result;
    pci->ConfigurationWrite16(4, 2);
    pci->ConfigurationRead16(4, &enabled);
    if (enabled == 2) {
        pci->MemoryRead32(bar, 0x448, &result.status);
        if (result.status != 0xffffffff) {
            result.verdict = pxie::FPGAProbe::doneClear;
            if (result.status & 0x20) {
                result.signature = 0xffffffff;
                pci->MemoryRead32(bar, 0x20000, &result.signature);
                if (result.signature == 0xffffffff || !result.signature)
                    result.verdict = pxie::FPGAProbe::unreadable;
                else
                    result.verdict = result.signature == 0x4f68696f ? pxie::FPGAProbe::matched
                                                                  : pxie::FPGAProbe::wrongSignature;
            }
        }
    }
    pci->ConfigurationWrite16(4, original);
    pci->ConfigurationRead16(4, &restored);
    result.restored = restored == original;
    if (!result.restored) result.verdict = pxie::FPGAProbe::unreadable;
    return result;
}
} // namespace topaz
