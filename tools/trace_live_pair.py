"""Compare the paired Live REF plan to NI-SCOPE 26.8 on an emulated board.

Only local pinned files are used. The two edge positions are synthetic.
There are no driver clients, PCI accesses or hardware DMA.
"""
import gc
import hashlib
import json
import subprocess
import sys

from trace_segmented import HI, LO, MEMORY, Mode, allocation, fetch, positions
from trace_live_depth import live_controller


def case(executable, n, quarter, trial, normal):
    span = MEMORY // 2
    length = 30976 if n == 4096 else n*4+256
    visible = n*quarter//8
    mode = Mode(1, length//8+visible, length//4-visible)
    q, ops = live_controller(2, mode)
    assert len(ops) == len(normal) == 319
    diff = [(a, b) for a, b in zip(normal, ops) if a != b]
    lead, trail = mode.pre//8, mode.post//8+9
    assert diff == [(('W', 0x20290, 160000), ('W', 0x20290, lead)),
                    (('W', 0x20298, 170001), ('W', 0x20298, trail))]
    start = 7131098
    count = visible//8
    ticks = [(lead+1, 15, LO), (span//64, 0, HI),
             (137*span//64+count-2, 0, LO), (3*span//64+count-length//64+2, 1, HI)]
    rows, words = [], []
    for dt, phase, raw in (ticks[trial], ticks[(trial+1) % 4]):
        ref = start+dt
        fine = (ref+3) << 12 | phase << 8 | raw
        stop = dt+trail
        words.extend(tag << 61 | v for tag, v in ((2, start), (3, ref), (7, ref), (5, fine), (4, stop)))
        rows.append([0, ref, fine, start, ref, stop*8])
        start = ref+trail+50
    if trial % 2:
        words[4], words[5] = words[5], words[4]
    starts = positions(q, 2, True, words, rows, mode)
    packet = " ".join(str(x) for x in [n//4096, quarter, *words])
    output = subprocess.run([executable, "--pair-compare"], input=packet+"\n", check=True, text=True,
                            capture_output=True, timeout=10)
    plan = iter(tuple(map(int, line.split())) for line in output.stdout.splitlines())
    reads = []
    assert allocation(q, (length-256)//8)[1] == ("supplied", length)
    for j, first in enumerate(starts):
        center = first+mode.pre
        base = (center-visible)//16*128
        witness = base if n == 4096 else (center//16*16-1024)*8
        assert next(plan) == (lead, trail, first, center)
        physical = 0
        for begin, size in [(witness, 16640), (base, length)]:
            groups = (size-256)//8
            end = begin+size
            boundary = (begin//span+1)*span
            seeks = (begin,) if end <= boundary else (boundary-size, boundary)
            for pos in seeks:
                assert first*8 <= pos and pos+size <= (first+mode.pre+mode.post)*8 <= rows[j][-1]*8
                skip = max(0, begin-pos)
                keep = min(end, pos+size)-max(begin, pos)
                p = pos//8
                result = fetch(size, points=groups, records=2, index=j, slot_bytes=span,
                               window=(q, p, p+groups))["ops"]
                assert len(result) == 29
                regs = [(addr, v) for op, addr, v in result if op == "W" and addr in (0x2101c, 0x21020, 0x21018)]
                assert regs == [(0x2101c, j*span), (0x21020, (j+1)*span), (0x21018, j*span+pos % span)]
                assert next(plan) == (begin, size, regs[-1][1], skip, keep)
                physical += 1
        reads.append(physical)
    assert next(plan, None) is None
    return dict(first=starts, reads=reads, exchanged=bool(trial % 2), lead=lead, trail=trail,
                configurationSHA256=hashlib.sha256(json.dumps(ops, separators=(',', ':')).encode()).hexdigest())


def run(executable):
    _, normal = live_controller(2)
    results = []
    for n in (4096, 16384, 65536):
        for quarter in (1, 2, 3):
            cases = []
            for trial in range(4):
                cases.append(case(executable, n, quarter, trial, normal))
                gc.collect()
            expected = [2, 4, 4 if n == 4096 else 3, 3]
            assert [c['reads'][0] for c in cases] == expected
            assert [c['reads'][1] for c in cases] == expected[1:]+expected[:1]
            results.append(dict(points=n, percent=quarter*25, cases=cases))
    print(json.dumps(dict(source="NI-SCOPE 26.8 virtual board", records=2, advanceTicks=257, layouts=results), indent=2))


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 3:
        sys.exit("usage: python tools/trace_live_pair.py NI_DIRECTORY LIVE_DEPTH_TEST")
    run(sys.argv[2])
