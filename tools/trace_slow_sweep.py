"""Recompute the paired-clock sweep with NI 26.8 in isolated memory.

The NI expert supplies the rate, mode, input count and trigger lengths.
User/kernel handoff, readiness, clock, write cursor and DMA target are
simulated. No device is opened. In particular the mock register reads
cannot confirm what the board will return after clock selection.
"""
import argparse
import gc
from hashlib import sha256
import json
from pathlib import Path
import sys

from trace_count_binding import Mapped, attributes, dmf_ids, setup, steady_timing
from trace_fetch import Settings
from trace_rate_chain import Board, SPAN, allocation, fetch

PROFILES = ((5, 500), (6, 2500), (9, 5000), (15, 12500))
GROUPS = 3840
STEP = 8 * GROUPS
WINDOW = STEP + 256


def verify(root, full):
    dmf_ids(root)
    attributes(root)
    model = Mapped(root)
    model.connect()
    model.bind_sizes()
    model.bind_mode()
    _, sizes = Settings(root).compute(3, 1, True)
    assert sizes == (4, 2, 2)
    transitions = steady_timing(4)
    evidence = []
    for seconds, divisor in PROFILES:
        # The .pxstream transport stores four words per raw group. The NI
        # two-input reader sees two words per input per raw group.
        n = (seconds*1250000000 + divisor*GROUPS - 1)//(divisor*GROUPS)
        result, fields = model.program(divisor, 1, 2048, 4160)
        assert result[1:] == (divisor, 4, (0, 1, 2, 3))
        assert [fields[k] for k in (0x70, 0x220, 0x280, 0x2cc)] == [1, 16, 1, 2]
        progress = (n+1)*STEP
        assert progress < SPAN
        expected = [
            (0x20134, 0xe801e848), (0x20424, 0), (0x20420, 0x32000000 | divisor),
            (0x2042c, 1), (0x20290, 128*divisor), (0x20294, 0),
            (0x20298, 136*divisor+1), (0x2029c, 0), (0x20420, 0x0a000000 | divisor),
            (0x202a0, 2), (0x202a4, 0),
        ]
        allowed = {k for k, _ in expected}
        def configured():
            q = Board()
            counts, ops = setup(result, fields, sizes, board=q)
            assert len(ops) == 970 and counts == (128*divisor, 136*divisor+1)
            writes = [(k, v) for op, k, v in ops if op == "W" and k in allowed]
            assert writes == expected, writes
            assert q.g(q.s+0xb8, 4) == 2
            assert allocation(q, 2*GROUPS, 2)[1] == ("supplied", WINDOW)
            q.bus.update({0x2109c: progress, 0x210a0: 0, 0x210a4: 0, 0x210a8: 0, 0x201a0: 5})
            return q
        selected = {0, 1, n//2, n-2, n-1}
        for bit in range(22, 28):
            boundary = (1 << bit)//STEP
            selected.update(k for k in (boundary-1, boundary, boundary+1) if 0 <= k < n)
        digest, calls = sha256(), 0
        for i in range(n) if full else sorted(selected):
            # Allocate a fresh instance before the fixture heap fills.
            # Each sees identical rate settings and a fixed live cursor.
            if calls%256 == 0:
                q = configured()
                gc.collect()
            start = i*2*GROUPS
            ops = fetch(WINDOW, points=2*GROUPS, columns=2, records=2, index=0,
                        slot_bytes=SPAN, window=(q, start, start+2*GROUPS), acquiring=True)["ops"]
            writes = [(k, v) for op, k, v in ops if op == "W"]
            assert len(ops) == 29 and writes == [
                (0x24818, 512), (0x24800, 1), (0x24800, 512),
                (0x2101c, 0), (0x21020, SPAN), (0x21018, i*STEP),
                (0x24800, 4), (0x24800, 0), (0x24810, WINDOW), (0x24800, 256),
                (0x21088, 16), (0x24800, 0), (0x24800, 512), (0x21088, 32)
            ], (divisor, i, writes)
            digest.update(json.dumps(writes, separators=(",", ":")).encode("ascii"))
            calls += 1
        assert calls == (n if full else len(selected))
        evidence.append(dict(seconds=seconds, divisor=divisor, limit=n, groups=n*GROUPS,
                             slotBytes=SPAN, setup=[(hex(k), hex(v)) for k, v in expected],
                             fetches=calls, inputPoints=2*GROUPS, creditBytes=WINDOW,
                             operations=calls*29, fetchWriteSHA256=digest.hexdigest()))
        print(divisor, calls, "verified NI reads", file=sys.stderr, flush=True)
    return dict(profiles=evidence, full=full, transitions=transitions, driver="26.8",
                registerReadbackVerified=False, sampleOrderVerified=False,
                physicalChannelsVerified=False, hardwareWrites=0)


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("run without -O")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--all", action="store_true")
    parser.add_argument("--verify", type=Path, help="replay all windows and compare the saved receipt")
    args = parser.parse_args()
    result = verify(args.root, args.all or args.verify is not None)
    encoded = json.dumps(result, indent=2, sort_keys=True, allow_nan=False) + "\n"
    if args.verify is not None:
        if args.verify.read_bytes() != encoded.encode():
            raise SystemExit("NI slow-clock receipt differs")
        print(sum(row["fetches"] for row in result["profiles"]), "reads match the NI slow-clock receipt")
    else:
        print(encoded, end="")
