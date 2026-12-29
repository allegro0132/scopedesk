"""Compare every Live REF trip/reset DAC pair with a local NI 26.8 emulator.

Uses a synthetic numeric image. No driver access, PCI traffic or real DACs.
"""
from collections import Counter
from hashlib import sha256
import json
from pathlib import Path
import struct
import subprocess
import sys

from trace_control_plan import DC, HIGH_Z, Key, mapping, synthetic
from trace_edge_binding import Attached
from trace_edge_levels import fp
from trace_offset_builder import Offset


def compare(root, executable):
    blob = (root / "files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0").read_bytes()
    trigger = Attached(blob)
    trigger.bind()
    bias = Offset(blob)
    data = synthetic()
    raw = subprocess.run([executable, "--comparator-plans"], input=data, capture_output=True,
                         check=True, timeout=20).stdout
    entries, gain, edges = mapping()
    controls, active, counts = {}, {}, Counter()

    def read(pos, fmt="<f"):
        return struct.unpack_from(fmt, data, pos)[0]

    for ch in (0, 1):
        origin, span, intercept = [entries[Key(f, ch, 4, HIGH_Z, DC, 20, 1000)] for f in (11, 12, 13)]
        params = {114: read(gain[2*ch, HIGH_Z, 1.]), 11: read(origin, "<I"), 13: read(intercept)}
        code = bias.evaluate(ch, 1., 0., float(HIGH_Z), 20e6, DC, params)
        controls[ch] = code, fp(bias.writes[0x198]), read(span)

    rows = set()
    for line in raw.splitlines():
        fields = line.split()
        key, ch, rising, uv, width, dac, lo, hi = map(int, fields[:8])
        center, span = map(float, fields[8:])
        assert (dac, center, span) == controls[ch]
        assert width == (0, 1, 5, 10)[key >> 10 & 3] and rising in (0, 1)
        assert -250000 <= uv <= 250000 and uv % 2500 == 0
        assert abs(uv+(1-2*rising)*(width or 2.5)*10000) <= 275000
        entry = ch, rising, uv, width
        assert entry not in rows
        rows.add(entry)
        polarity = 10280 if rising else 10171
        levels = {k: (read(edges[ch, polarity, k, 0], "<I"), read(edges[ch, polarity, k, 1]))
                  for k in (10469, 10470)}
        wanted = trigger.evaluate(ch, rising, span, center, uv/1e6, True, 1., 0., levels, width_v=width/100.)
        assert (lo, hi) == tuple(wanted), (entry, (lo, hi), wanted)
        assert trigger.writes[0xf0] & 0xffffffff == 10469+rising
        assert trigger.u.mem_read(trigger.settings+0x3a8, 12) == struct.pack("<III", lo, hi, 2)
        assert active.setdefault((ch, rising, uv), wanted[rising]) == wanted[rising]
        counts[width] += 1
    assert counts == {0: 804, 1: 804, 5: 764, 10: 684} and len(active) == 804
    return dict(source="NI-SCOPE 26.8 virtual comparator", syntheticTable=True, nominalRangeMV=1000,
                pairsByRequestedPercent=dict(counts), distinctTripSettings=len(active),
                totalPairs=len(rows), plansSHA256=sha256(raw).hexdigest())


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 3:
        sys.exit("usage: python tools/trace_live_comparators.py NI_DIRECTORY LIVE_REF_TEST")
    print(json.dumps(compare(Path(sys.argv[1]), Path(sys.argv[2]).resolve()), indent=2, sort_keys=True))
