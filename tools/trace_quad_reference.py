"""Reproduce the single-input Topaz ADC configuration in isolated NI 26.8 VMs.

Compares mode selection, calibration keys, the normal-mode tail and selector
1 with the driver. The bus, calibration sentinels and ADC answers are virtual.
This cannot prove tone amplitude, physical phase, column order or a trigger.
"""
import json
from pathlib import Path
import struct
import sys

from calibration_map import Entry, HIGH_BANDS, HIGH_Z, layout
from inspect_niscope import inspect_packages
from trace_adc_alignment import trial
from trace_adc_trim import Table, Expert, TOPAZ
from trace_calibration import Runtime, regid
from trace_frontend_commit import verify as commit
from trace_offset_builder import Offset


def channel_table(blob, channel, mode):
    t = Offset(blob)
    first, end = t.get(t.table + 8), t.get(t.table + 16)
    row, = [p for p in range(first, end, 56) if t.get(p + 8, 4) == mode]
    assert [t.get(row + i, 4) for i in (0, 4, 8, 48)] == [channel, 4, mode, 2 * channel]
    cores = range(t.get(row + 16), t.get(row + 24), 4)
    assert [t.get(a, 4) for a in cores] == [0, 1, 2, 3]
    for pos, value in ((8, row), (16, row + 56), (32, row + 56)):
        t.put(t.dual + pos, value)
    t.call(0x36b8a0, t.dual, t.status)
    t.bank_mode = t.u.reg_read(regid("rax"))
    assert t.bank_mode == mode
    for band in HIGH_BANDS:
        # Checks slope key 114 at ADC 0/2 and logical input keys 11/13.
        t.evaluate(channel, 1., 0., band=band * 1e6)


class LogicalScale(Runtime):
    """A logical CH1/mode 10 lookup visits the empty node once before a hit.

    Require the actual success path and the sentinel returned by the typed
    getter. Do not accept a default just because an empty lookup occurred.
    """
    miss = None
    misses = 0

    def resolved(self, u, addr, *args):
        node = u.reg_read(regid("r12"))
        empty = self.get(node + 0x340, 4)
        key = self.pending.key
        if empty:
            assert empty == 1 and key.channel == 1 and key.mode == 10
            assert self.miss is None and not any(self.get(node + p, 4)
                                                  for p in (0x250, 0x258, 0x268))
            self.miss = key
            self.misses += 1
            return
        assert self.miss == (key if key.channel else None)
        self.miss = None
        super().resolved(u, addr, *args)


def scale_keys():
    # The converter selects ADC 2 for CH1. Voltage keys still use *logical*
    # CH1 with mode 10. The actual tree lookup below checks -528, including
    # the difference from using the physical ADC index on this path.
    for entry in layout(True):
        k = entry.key
        if (k.field in (11, 12, 13) and k.mode == 4 and k.ohm == HIGH_Z
                and k.range_mv == 1000 and k.bandwidth_mhz in HIGH_BANDS):
            yield Entry(k._replace(mode=(8, 10)[k.channel]), entry.offset - 528, entry.tag)


def verify(directory):
    files = inspect_packages(directory)
    blob = files["engine"]
    path = Path(__file__).resolve().parents[1] / "tests" / "tomic-frontend.json"
    rows = [r for r in json.loads(path.read_text())["rows"]
            if r[0] == HIGH_Z and r[1] == 1 and r[4] == 0]
    assert [r[3] or 300 for r in rows] == list(HIGH_BANDS)
    packed = b"".join(struct.pack("<4I", v, 1023 - v, v ^ 341, 7)
                      for v in (0, 511, 512, 1023))
    spec = Expert(blob).make(TOPAZ, True)
    seen = set()
    for ch, mode in enumerate((8, 10)):
        channel_table(blob, ch, mode)
        steps = trial(packed, [0, 1, 2, 5], mode)
        assert steps == 241
        for row in rows:
            commands = []
            assert commit(directory, [row, row], ch, True, route=1, trace=commands) == 71
            selector = [y for x, y in commands if x == 0x02520701]
            assert selector == [0xe0, 0xe0, 0xe0, 0xe1 + ch]
        print(f"CH{ch} mode {mode}, four cores, {steps} alignment steps and 3 x 71 front-end steps")
        table = Table(files["runtime"])
        table.generate(spec)
        table.verify(mode)
        assert not seen.intersection(table.previous)
        seen.update(table.previous)
        del table
    assert len(seen) == 24
    rt = LogicalScale(files["runtime"])
    rt.generate(spec)
    keys = list(scale_keys())
    assert len({k.offset for k in keys}) == len(keys) == rt.lookup(keys) == 18
    assert rt.misses == 9 and rt.miss is None
    print("Topaz single-input scale: 18 independent CH0/CH1 lookups, each 528 bytes before the paired row")


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 2:
        sys.exit("usage: python3 tools/trace_quad_reference.py NI_LINUX_DIRECTORY")
    verify(Path(sys.argv[1]))
