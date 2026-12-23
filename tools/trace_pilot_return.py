"""Offline comparison of the fixed wideband A1 pilot with NI-SCOPE 26.8."""
import argparse
import json
from pathlib import Path
import struct
import subprocess

from trace_control_plan import mapping, Key, HIGH_Z, DC
from trace_edge_binding import Attached
from trace_edge_levels import fp
from trace_offset_builder import Offset
from verify_analog import coefficients
from verify_burst import returns
from verify_calibration import validate


def compare(trigger, offset, tool, data):
    cells, gains, edges = mapping()

    def read(at, fmt="<f"):
        return struct.unpack_from(fmt, data, at)[0]

    mid, span, zero = [cells[Key(field, 1, 4, HIGH_Z, DC, 300, 1000)] for field in (11, 12, 13)]
    values = {114: read(gains[2, HIGH_Z, 1.]), 11: read(mid, "<I"), 13: read(zero)}
    calibration = {t: (read(edges[1, 10280, t, 0], "<I"), read(edges[1, 10280, t, 1]))
                   for t in (10469, 10470)}

    def bias(mv):
        return offset.evaluate(1, 1., -mv / 1000., float(HIGH_Z), 300e6, DC, values)

    neutral = bias(0)
    center = fp(offset.writes[0x198])
    blank = b"\x93" * 0x700
    for width in (0, 60):
        trigger.u.mem_write(trigger.settings, blank)
        pair = trigger.evaluate(1, True, read(span), center, 0., True, 1., 0., calibration,
                                width_v=width/1000.)
        raw = blank[:0x3a8] + struct.pack("<3I", *pair, 2) + blank[0x3b4:]
        assert trigger.u.mem_read(trigger.settings, len(blank)) == raw
        p = coefficients(data, 1, True, version=303, range_mv=1000, band=300, step_scale=True, width_mv=width)
        assert (p["lowDAC"], p["highDAC"]) == tuple(pair)
        if width == 0:
            original = pair
    assert pair[0] < original[0] and pair[1] == original[1]
    targets = [125, 42, 4, -57, -125]
    steps = [bias(x) for x in targets]
    assert steps[1:-1] == returns(data, 1, True, steps[0], steps[-1], 1000, 300, pilot=True)
    actual = subprocess.run([tool, "--pilot-return"], input=data, capture_output=True, check=True, timeout=15)
    assert list(map(int, actual.stdout.split())) == [*pair, neutral, *steps]
    levels = [((dac - values[11]) / values[114] - values[13]) * 1000. for dac in steps]
    assert all(abs(v - t) <= 1 for v, t in zip(levels, targets))
    clearance = min(levels[-2] - p["lowMV"], p["lowMV"] - levels[-1])
    assert clearance >= 23
    return dict(unchangedRising=True, steps=len(steps), minimumReturnMarginMV=round(clearance, 4),
                rearmMV=round(p["lowMV"], 4), triggerMV=round(p["highMV"], 4),
                carryBeforeZero=steps[1] >= 32768 > steps[2] > neutral)


def main():
    if not __debug__:
        raise SystemExit("assertions required")
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("ni", type=Path)
    cli.add_argument("preflight", type=Path)
    cli.add_argument("setup", type=Path)
    args = cli.parse_args()
    blob = (args.ni / "files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0").read_bytes()
    trigger = Attached(blob)
    trigger.bind()
    offset = Offset(blob)
    tables = {}
    for card in "AB":
        table = json.loads((args.setup / f"{card}-calibration.json").read_bytes())
        data = validate(table, card, table["registryID"], table["version"])
        tables[card] = compare(trigger, offset, args.preflight, data)
    print(json.dumps(tables, sort_keys=True, indent=2))


if __name__ == "__main__":
    main()
