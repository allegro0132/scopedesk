"""Compare fractional reference positions against the NI 26.8 timing kernel.

Offline only. Replay synthetic event packets in the pinned virtual device.
The two ranges are numerical endpoints from the SD200 under test. Neither
the rest of the calibration table nor a device connection is required.
"""
import hashlib
import json
import struct
import sys
from collections import Counter
from pathlib import Path

from trace_analog_windows import FULL, SLOW, fixture, replay
from trace_segmented import controller, positions, source, timing, LO, HI, PRE, POST


def expected(start, ref, fine, lo, hi, mode):
    # Absolute numerators in the NI helper are multiples of 400 ps / width.
    # Use Python's arbitrary-precision integers, then divide against the
    # selected record's own start. NI exposes both quantities before flooring.
    width = hi - lo
    raw = fine & 255
    phase = (fine >> 8) & 15
    point = (16 * ref + phase) * width - (min(max(raw, lo), hi) - lo)
    unit = 2 * mode.divisor * width
    startnum = start * 16 * width
    whole, fraction = divmod(point - startnum, unit)
    first = whole - mode.pre
    assert first >= 0
    origin = startnum + first * unit
    return (1, first + mode.pre + mode.post, point, first, origin, raw), fraction


def sweep(mode, lo, hi, size):
    histogram = Counter()
    digest = hashlib.sha256()
    def run(q, dest, segments):
        off = q.alloc(16)
        out = [q.alloc(8) for _ in range(6)]
        for i, (start, ref, event, groups) in enumerate(segments):
            target = dest + 48*i + 16
            assert q.g(target) == event
            for phase in range(16):
                for code in range(256) if size == 256 else (0, lo-1, lo, lo+1, hi-1, hi, hi+1, 255):
                    word = (event & ~4095) | (phase << 8) | code
                    q.p(target, word)
                    q.call(1212, q.t, i, 3, off, 0, *out, q.status)
                    read = tuple(q.g(x) for x in out)
                    want, fraction = expected(start, ref, word, lo, hi, mode)
                    assert read == want, (mode, i, phase, code, read, want)
                    assert read[1] <= groups
                    digest.update(struct.pack('<II6Q', i, phase, *read))
                    histogram['checked'] += 1
                    histogram['fractional'] += int(fraction != 0)
                    histogram['clamped'] += int(code < lo or code > hi)
                    histogram['borrowed'] += int(phase == 0 and code > lo)
            q.p(target, event)
    replay(fixture(300001, 612504, 11, mode), lo, hi, mode=mode, timing_check=run)
    return dict(divisor=mode.divisor, low=lo, high=hi, **histogram,
                sha256=digest.hexdigest())


def slots(n):
    q, _ = controller(n, True)
    words, rows = source(n, True)
    positions(q, n, True, words, rows)
    offsets = []
    for i, (_, ref, fine, start, _, _) in enumerate(rows):
        want, fraction = expected(start, ref, fine, LO, HI, FULL)
        got = tuple(timing(q, i, 3))
        assert got == want
        assert got[2]-got[4] == PRE * 2*(HI-LO) + fraction
        offsets.append(fraction)
    return dict(records=n, offsets=offsets, denominator=2*(HI-LO))


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) not in (2, 3) or len(sys.argv)==3 and sys.argv[2]!='--all':
        sys.exit('usage: python tools/trace_reference_time.py NI_LINUX_DIRECTORY [--all]')
    full = len(sys.argv) == 3
    results = [sweep(m, lo, hi, 256 if full else 8)
               for lo,hi in ((73,171), (75,178)) for m in (FULL,SLOW)]
    print(json.dumps(dict(kernel='nihsdrk0001212', synthetic=True, exhaustive=full,
                          cases=results, slots=[slots(n) for n in (2,4,8)]),
                     indent=2, sort_keys=True))
