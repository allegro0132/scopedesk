"""NI 26.8 offline comparison for single-slot Live REF hardware depths.

Use local pinned NI packages and the isolated live_depth test. Completion,
timestamps and host services are simulated. No PCI I/O.
"""
import gc
import hashlib
import json
import subprocess
import sys

from trace_segmented import HI, LO, MEMORY, Mode, allocation, controller, fetch, positions


def live_controller(slots, origin=0):
    # The NI time settings are in calibrated sub-sample units. The older
    # pattern fixture used a unit TDC span. At analog endpoints 171/73,
    # passing 4112 directly would select three ticks instead of 257.
    board, ops = controller(slots, True, origin, intervals=(0, 0, 257*16*(HI-LO)))
    assert [(a, v) for op, a, v in ops if op == "W" and a in (0x201cc, 0x201c8, 0x201d0)] == [
        (0x201cc, 0), (0x201c8, 0), (0x201d0, 257)]
    return board, ops


def case(executable, n, quarter, dt, phase, raw, normal):
    length = 30976 if n == 4096 else n*4+256
    visible = n*quarter//8
    mode = Mode(1, length//8+visible, length//4-visible)
    q, ops = live_controller(1, mode)
    assert len(ops) == len(normal) == 319
    diff = [(a, b) for a, b in zip(normal, ops) if a != b]
    lead, trail = mode.pre//8, mode.post//8+9
    assert diff == [(('W', 0x20290, 160000), ('W', 0x20290, lead)),
                    (('W', 0x20298, 170001), ('W', 0x20298, trail))]
    start = 7131098
    ref = start+dt
    fine = (ref+3) << 12 | phase << 8 | raw
    stop = dt+trail
    words = [tag << 61 | v for tag, v in ((2, start), (3, ref), (7, ref), (5, fine), (4, stop))]
    rows = [[0, ref, fine, start, ref, stop*8]]
    first, = positions(q, 1, True, words, rows, mode)
    center = first+mode.pre
    base = (center-visible)//16*128
    witness = base if n == 4096 else (center//16*16-1024)*8
    packet = " ".join(str(x) for x in [n//4096, quarter, *words])
    output = subprocess.run([executable, "--compare"], input=packet+"\n", check=True, text=True,
                            capture_output=True, timeout=10)
    plan = [tuple(map(int, line.split())) for line in output.stdout.splitlines()]
    assert plan[0] == (lead, trail, first, center)
    physical = []
    # positions has checked k730 for the witness. Check its allocation
    # for the full transfer before fetch attaches a virtual DMA channel.
    assert allocation(q, (length-256)//8)[1] == ("supplied", length)
    for begin, size in [(witness, 16640), (base, length)]:
        groups = (size-256)//8
        end = begin+size
        boundary = (begin//MEMORY+1)*MEMORY
        seeks = (begin,) if end <= boundary else (boundary-size, boundary)
        for pos in seeks:
            assert first*8 <= pos and pos+size <= (first+mode.pre+mode.post)*8 <= stop*64
            skip = max(0, begin-pos)
            keep = min(end, pos+size)-max(begin, pos)
            p = pos//8
            result = fetch(size, points=groups, slot_bytes=MEMORY, window=(q, p, p+groups))["ops"]
            assert len(result) == 29
            requested = [(addr, v) for op, addr, v in result if op == "W" and addr in (0x2101c, 0x21020, 0x21018)]
            assert requested == [(0x2101c, 0), (0x21020, MEMORY), (0x21018, pos % MEMORY)]
            physical.append((begin, size, requested[-1][1], skip, keep))
    assert physical == plan[1:]
    return dict(dt=dt, first=first, reads=len(physical), lead=lead, trail=trail,
                configurationSHA256=hashlib.sha256(json.dumps(ops, separators=(',', ':')).encode()).hexdigest())


def run(executable):
    _, normal = live_controller(1)
    results = []
    for n in (4096, 16384, 65536):
        for quarter in (1, 2, 3):
            # Two samples per input and eight such groups per FPGA tick.
            count = n*quarter//64
            length = 30976 if n == 4096 else n*4+256
            first = length//64+count
            last = 74*MEMORY//64
            ticks = [(first+1, 15, LO), (MEMORY//64, 0, HI),
                     (last+count-2, 0, LO), (last+count-length//64+2, 1, HI)]
            cases = []
            for dt, phase, raw in ticks:
                cases.append(case(executable, n, quarter, dt, phase, raw, normal))
                gc.collect()
            assert [c['reads'] for c in cases] == [2, 4, 4 if n == 4096 else 3, 3]
            results.append(dict(points=n, percent=quarter*25, cases=cases))
    print(json.dumps(dict(source="NI-SCOPE 26.8 virtual board", records=1, advanceTicks=257, layouts=results), indent=2))


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 3:
        sys.exit("usage: python tools/trace_live_depth.py NI_DIRECTORY LIVE_DEPTH_TEST")
    run(sys.argv[2])
