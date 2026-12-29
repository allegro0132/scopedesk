"""NI-SCOPE 26.8 virtual comparison for the two-record Live REF holdoff.

The NI attribute builder, full-rate time quantum and Topaz register setup
run on the emulated bus. TDC bounds and record geometry are model inputs.
Nothing is submitted to the driver or to PCI.
"""
import gc
import hashlib
import json
from pathlib import Path
import sys

from trace_holdoff import Holdoff, Timebase, attributes, fp
from trace_rate_binding import Clock
from trace_segmented import Mode, controller


def verify(directory):
    attributes(directory)
    blob = (directory/"files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0").read_bytes()
    clk = Clock(directory, 2)
    clk.bind_flags()
    divider, _, fields = clk.issue(1, 3, 0)
    rate = fp(fields[0xe8])
    assert divider == 1 and rate == 2.5e9
    timebase, hold = Timebase(blob), Holdoff(blob)
    output = []
    for hi, lo in [(171, 73), (178, 75)]:
        unit = timebase.quantum(hi, lo, rate/2, 2)
        assert unit == timebase.quantum(hi, lo, rate, 1)
        for n in (4096, 16384, 65536):
            for quarter in (1, 2, 3):
                length = (30976 if n == 4096 else 4*n+256)//8
                visible = n*quarter//8
                mode = Mode(1, length+visible, 2*length-visible)
                intervals = []
                for us in (0, 2500, 5000, 10000, 20000):
                    delay, initial = hold.evaluate(us*1.e-6, 0., unit, pre=mode.pre, post=mode.post)
                    ticks = us*625//4
                    scale = (hi-lo)*16
                    assert initial == 0 and delay == ticks*scale
                    board, ops = controller(2, True, mode, tdc=(hi, lo), intervals=(delay, initial, 257*scale))
                    assert len(ops) == 319
                    select = [(a, v) for op, a, v in ops if op == "W" and a in (0x201cc, 0x201c8, 0x201d0)]
                    assert select == [(0x201cc, ticks), (0x201c8, 0), (0x201d0, 257)]
                    if not us:
                        baseline = ops
                    else:
                        assert [(a, b) for a, b in zip(baseline, ops) if a != b] == [
                            (("W", 0x201cc, 0), ("W", 0x201cc, ticks))]
                    intervals.append(dict(us=us, ticks=ticks, timingUnits=delay))
                    del board
                    gc.collect()
                output.append(dict(lower=lo, upper=hi, points=n, percent=25*quarter, intervals=intervals,
                                   baselineSHA256=hashlib.sha256(json.dumps(baseline, separators=(',', ':')).encode()).hexdigest()))
    return dict(source="NI-SCOPE 26.8 virtual board", records=2, nominalRate=int(rate), advanceTicks=257,
                configurations=len(output)*5, nonzero=len(output)*4, layouts=output)


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) not in (2, 3):
        sys.exit("usage: python tools/trace_live_holdoff.py NI_PACKAGES [NI_EXTRACTED_DIRECTORY]")
    print(json.dumps(verify(Path(sys.argv[-1])), indent=2))
