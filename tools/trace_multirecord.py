"""Compare the multi-record slot ring to NI-SCOPE 26.8 on an emulated board.

Only local pinned files are used. Trigger positions are synthetic. The NI
functions emit the arm sequence, the record addresses and the overwrite
decision. There are no driver clients, PCI accesses or hardware DMA.
"""
import gc
import hashlib
import json
import subprocess
import sys

from trace_segmented import HI, LO, MEMORY as PAIR_MEMORY, Mode, positions
from trace_live_depth import live_controller
from trace_capture import Board

# The driver divides both banks. The two-record sequence uses a quarter.
MEMORY = 1 << 31
RUN = 12288
SPANS = {4096: 1 << 18, 16384: 1 << 18, 65536: 1 << 20}
SEEK = (0x2101c, 0x21020, 0x21018)


def board(total, span, mode):
    """The same request as live_controller, with more records than slots."""
    q = Board()
    q.initialize()
    q.slot_bytes = span
    for off, value in ((0, 1), (4, 1), (8, HI), (12, LO), (0x20, mode.post), (0x24, mode.pre), (0x70, 8), (0x9c, 4)):
        q.p(q.tcfg+off, value, 4)
    q.p(q.tcfg+0x18, total)
    for pos, value in zip((0x48, 0x50, 0x110), (0, 0, 257*16*(HI-LO))):
        q.p(q.tcfg+pos, value)
    q.p(q.b+0x3c0, 0, 4)
    q.p(q.b+0xc0+3*20+8, 1, 4)
    q.p(q.b+0xc0+3*20+12, 1, 4)
    emulate = q.call

    def call(num, *params):
        # Memory settings the kernel receives from user space: slot count,
        # words per slot and the whole aperture.
        if num == 7651:
            for off, value in ((0xb0, MEMORY//span), (0xb4, span//2), (0xbc, MEMORY)):
                q.p(q.b+off, value, 4)
        return emulate(num, *params)

    q.call = call
    q.defaults()
    q.call(7650, q.m, q.status)
    return q, q.section()


def address(q, record, group):
    q.section()
    q.call(1177, q.s, 0, group, record, q.alloc(8), q.status)
    regs = [(a, v) for op, a, v in q.section() if op == "W"]
    assert [a for a, _ in regs] == list(SEEK)
    return [v for _, v in regs]


def refused(q, record, completed, total):
    """NI k1176 returns normally, or enters the error report for lost data."""
    error = next(a for a, n in q.ext.items() if n == "_8eb693750b4ae8a525c5dbf479bebbc5")
    codes = []
    q.handlers[error] = lambda: codes.append(q.arg(1) & 0xffffffff)
    q.call(1176, q.s, 0, 0, record, 0, completed, total, q.status)
    del q.handlers[error]
    assert codes in ([], [0xfffcf2ba])
    return bool(codes)


def ask(executable, lines):
    output = subprocess.run([executable, "--compare"], input="\n".join(lines)+"\n", check=True, text=True,
                            capture_output=True, timeout=20)
    return [tuple(map(int, line.split())) for line in output.stdout.splitlines()]


def case(executable, n, quarter, normal):
    span, tiles = SPANS[n], n//4096
    slots = MEMORY//span
    length = 30976 if n == 4096 else n*4+256
    visible = n*quarter//8
    mode = Mode(1, length//8+visible, length//4-visible)
    lead, trail = mode.pre//8, mode.post//8+9
    q, ops = board(RUN, span, mode)
    # Against the two-record sequence only the settings differ. The count,
    # slot size and memory have no other effect on the arm sequence.
    assert len(ops) == len(normal) == 319
    assert [(a, b) for a, b in zip(normal, ops) if a != b] == [
        (("W", 0x20290, 160000), ("W", 0x20290, lead)), (("W", 0x20298, 170001), ("W", 0x20298, trail)),
        (("W", 0x21014, PAIR_MEMORY//2), ("W", 0x21014, span)), (("W", 0x21010, PAIR_MEMORY), ("W", 0x21010, MEMORY)),
        (("W", 0x202a0, 2), ("W", 0x202a0, RUN))]

    count, turn = visible//8, span//64
    ticks = [(lead+1, 15, LO), (turn, 0, HI), (137*turn+count-2, 0, LO), (3*turn+count-length//64+2, 1, HI),
             (turn//2+lead, 7, 120), (9001*turn+count-length//128, 3, 99), (lead+17, 9, 200), (2*turn+lead+3, 12, 1)]
    start, rows, words = 7131098, [], []
    for dt, phase, raw in ticks:
        ref = start+dt
        fine, stop = (ref+3) << 12 | phase << 8 | raw, dt+trail
        words.extend(tag << 61 | v for tag, v in ((2, start), (3, ref), (7, ref), (5, fine), (4, stop)))
        rows.append([0, ref, fine, start, ref, stop*8])
        start = ref+trail+50
    for i in range(10, len(words), 10):
        words[i-1], words[i] = words[i], words[i-1]
    # Position in the record is independent of the ordinal.
    starts = positions(q, len(rows), True, words, rows, mode)

    checked = reads = 0
    for first in (0, slots-3, 2*slots-4 if 2*slots <= RUN else slots, RUN-len(rows)):
        plan = iter(ask(executable, [" ".join(map(str, ["p", tiles, quarter, RUN, first, len(rows), LO, HI, *words]))]))
        assert next(plan) == (span, slots, RUN, lead, trail, length)
        for j, origin in enumerate(starts):
            begin = (origin+mode.pre-visible)//16*128
            end, boundary = begin+length, (begin//span+1)*span
            seeks = (begin,) if end <= boundary else (boundary-length, boundary)
            assert next(plan) == (begin, (origin+mode.pre-visible) % 16, rows[j][-1]*8, len(seeks))
            for pos in seeks:
                assert origin*8 <= pos and pos+length <= rows[j][-1]*8
                skip = max(0, begin-pos)
                keep = min(end, pos+length)-max(begin, pos)
                assert next(plan) == (*address(q, first+j, pos//8), skip, keep)
                reads += 1
            checked += 1
        assert next(plan, None) is None

    ask_rows = []
    for total in (1, slots-1, slots, slots+1, RUN):
        for record in {0, 1, max(0, total-slots-1), max(0, total-slots), total-1}:
            if record < total:
                near = {record+1, record+slots-1, record+slots, record+slots+1, total}
                ask_rows += [(total, record, done) for done in near if record < done <= total]
    kept = ask(executable, [f"v {tiles} {total} {record} {done}" for total, record, done in ask_rows])
    lost = 0
    for (total, record, done), (keep,) in zip(ask_rows, kept, strict=True):
        assert keep == (not refused(q, record, done, total)), (total, record, done, keep)
        lost += not keep
    assert 0 < lost < len(ask_rows)
    return dict(points=n, percent=quarter*25, slotBytes=span, slots=slots, lead=lead, trail=trail, records=checked,
                reads=reads, retained=len(ask_rows)-lost, overwritten=lost,
                configurationSHA256=hashlib.sha256(json.dumps(ops, separators=(',', ':')).encode()).hexdigest())


def run(executable):
    _, normal = live_controller(2)
    layouts = []
    for n in SPANS:
        for quarter in (1, 2, 3):
            layouts.append(case(executable, n, quarter, normal))
            gc.collect()
    print(json.dumps(dict(source="NI-SCOPE 26.8 virtual board", records=RUN, apertureBytes=MEMORY, layouts=layouts), indent=2))


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 3:
        sys.exit("usage: python tools/trace_multirecord.py NI_DIRECTORY MULTI_RECORD_TEST")
    run(sys.argv[2])
