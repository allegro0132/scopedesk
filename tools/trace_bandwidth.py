"""Tomic's high-impedance override of the generic full bandwidth ID."""
from pathlib import Path
import sys
from trace_edge_levels import Builder, bits, fp
from trace_frontend import attributes, TOPAZ


def check(data):
    table = attributes(data, TOPAZ)
    b = Builder(data)
    # Stub the common builder which has already resolved the generic
    # bandwidth vector. Exercise only the product override, with the
    # two scalar limits checked during the real constructor in attributes().
    b.hook(0x24aac0, lambda *_: b.ret())
    b.put(b.params + 0x1e8, bits(300e6))
    b.put(b.params + 0x1f8, bits(500e6))
    freq, idx = [b.storage(i) for i in (0x118, 0x120)]
    count = 0
    for ohms in (1e6, 50.):
        for request, resolved, generic in zip([20e6, 175e6, 0.], table["bandwidthHz"], table["bandwidthIDs"]):
            b.dep_value(0xe8, request)
            b.dep_value(0x108, 0.)
            b.dep_value(0x138, ohms)
            b.put(freq, bits(resolved))
            b.put(idx, generic)
            b.writes.clear()
            b.call(0x372440, b.obj, b.status)
            override = request == 0 and ohms == 1e6
            assert fp(b.get(freq)) == (300e6 if override else resolved)
            assert b.get(idx, 4) == (18 if override else generic)
            assert b.writes == ({0x108: bits(300e6), 0xe8: bits(300e6)} if override else {})
            count += 1
    return count


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 2:
        sys.exit("usage: python3 tools/trace_bandwidth.py NI_LINUX_DIRECTORY")
    obj = Path(sys.argv[1]) / "files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0"
    print("NI bandwidth:", check(obj.read_bytes()), "paths, full 300 MHz at 1 MΩ and 500 MHz at 50 Ω")
