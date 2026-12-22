#include "../Driver/Topaz/TopazDevice.hpp"
#include <cassert>
#include <cstdio>
using F = pxie::FPGAProbe;

struct PCI {
    uint16_t command = 0;
    uint32_t status = 0x20, ohio = 0x4f68696f, reads = 0, toggles = 0;
    bool decode = true, restore = true;
    void ConfigurationRead16(unsigned address, uint16_t *v) {
        assert(address == 4);
        *v = command;
    }
    void ConfigurationWrite16(unsigned address, uint16_t value) {
        assert(address == 4 && toggles < 2 && value == (toggles == 0 ? 2 : 0));
        if (toggles++ ? restore : decode) command = value;
    }
    void MemoryRead32(unsigned index, unsigned address, uint32_t *v) {
        assert(index == 11 && command == 2 && reads < 2 && address == (reads ? 0x20000 : 0x448));
        *v = reads++ ? ohio : status;
    }
    // A compile failure if the check path ever tries a BAR write.
    void test(F expected, unsigned count, bool restored = true) {
        auto result = topaz::recheck(this, 11);
        assert(result.restored == restored && result.verdict == expected && reads == count);
        if (restored) assert(command == 0 && toggles == 2);
        if (reads == 1) assert(!result.signature);
        if (reads == 2) assert(result.signature == ohio && result.status == status);
    }
};
int main() {
    constexpr topaz::Pair pair{{13, 0x700, true}, {11, 0x600, true}};
    static_assert(pair.allow(13, 0x700) && pair.allow(11, 0x600));
    constexpr auto exact = topaz::Policy::exact, chassis = topaz::Policy::chassis;
    constexpr auto original = topaz::attach(pair,13,0x700,exact,false);
    static_assert(original.isA() && !original.isB() && original.matches(pair,13,0x700));
    static_assert(!topaz::attach(pair,31,0x700,exact,true).entry);
    static_assert(!topaz::attach(pair,13,0x700,chassis,false).entry);
    static_assert(!topaz::attach(pair,31,0x700,chassis,false).entry);
    static_assert(!topaz::attach(pair,0,0x700,chassis,true).entry);
    static_assert(!topaz::attach(pair,31,0x710,chassis,true).entry);
    static_assert(!topaz::attach(pair,11,0x700,chassis,true).entry);
    static_assert(!topaz::attach(pair,13,0x600,chassis,true).entry);
    static_assert(!topaz::attach({{13,0x700,true},{11,0x600,false}},31,0x600,chassis,true).entry);
    static_assert(!topaz::attach({{13,0x700,true},{13,0x600,true}},31,0x700,chassis,true).entry);
    static_assert(!topaz::attach({{13,0x700,true},{11,0x700,true}},31,0x700,chassis,true).entry);
    constexpr auto a = topaz::attach(pair,31,0x700,chassis,true);
    constexpr auto b = topaz::attach(pair,32,0x600,chassis,true);
    static_assert(a.isA() && !a.isB() && !b.isA() && b.isB());
    static_assert(a.matches(pair,31,0x700) && b.matches(pair,32,0x600));
    static_assert(!a.matches(pair,13,0x700) && !b.matches(pair,11,0x600));
    static_assert(!a.matches(pair,32,0x700) && !b.matches(pair,31,0x600));
    static_assert(!a.matches(pair,31,0x600) && !b.matches(pair,32,0x700));
    static_assert(!pair.allow(13, 0x600) && !pair.allow(11, 0x700) && !pair.allow(0, 0x700));
    static_assert(!topaz::Pair{{13,0x700, true}, {11,0x600,false}}.allow(11, 0x600));
    static_assert(!topaz::Pair{{13,0x700, true}, {13,0x600,true}}.allow(13, 0x700));
    static_assert(!topaz::Pair{{13,0x700, true}, {11,0x700,true}}.allow(11, 0x700));
    uint32_t busy = 0;
    {
        topaz::Lock a(busy);
        assert(a.flag);
        { topaz::Lock b(busy); assert(!b.flag); }
        assert(busy == 1);
    }
    assert(busy == 0);
    PCI{}.test(F::matched, 2);
    PCI{0, 1}.test(F::doneClear, 1);
    PCI{0, 0xffffffff}.test(F::unreadable, 1);
    PCI{0, 0x21, 0}.test(F::unreadable, 2);
    PCI{0, 0x20, 0xffffffff}.test(F::unreadable, 2);
    PCI{0, 0x24, 42}.test(F::wrongSignature, 2);
    PCI bad; bad.decode = false; bad.test(F::unreadable, 0);
    PCI fail; fail.restore = false; fail.test(F::unreadable, 2, false);
    PCI active{4}; active.test(F::unreadable, 0, false);
    assert(active.command == 4 && !active.toggles);
    std::puts("Topaz: fixed entry/BDF pairs, exclusive access and 9 readback scenarios passed");
}
