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
BULK_PROFILES = ((1, 125), (1, 100), (1, 80), (1, 50))


def bulk_positions(n, step, width):
    """Logical block intervals and a physical plan independent of the C header."""
    reads = []
    for start in range(0, n*step, step):
        boundary = (start//SPAN+1)*SPAN
        if start+width <= boundary:
            reads.append((start, start))
        else:
            assert 0 < boundary-start < step
            reads += [(boundary-width, boundary)]*2 + [(boundary, boundary)]*2
    assert len(reads) == n + 3*(n*step//SPAN)
    return reads


def rolling_positions(laps, extra, step, width):
    """Start the ordinary window grid at zero on every Live lap."""
    assert 0 < extra < SPAN//step and laps > 0 and 0 < SPAN % step < step
    plan = []
    for lap in range(laps):
        base = lap*SPAN
        plan += [(base+i*step, base+i*step) for i in range(SPAN//step)]
        end = base+SPAN
        plan += [(end-width, end)]*2 + [(end, end)]
    plan += [(laps*SPAN+i*step, laps*SPAN+i*step) for i in range(extra)]
    return plan


def verify(root, full, bulk=False, turns=False, large=False, eight=False, fast=False, rolling=False):
    # The 16-, 64- and 256-block profiles use 256 bytes of overlap exactly once
    # per physical transfer. Every position and credit comes from NI.
    assert not turns or bulk
    assert not large or turns
    assert not eight or large
    assert not fast or eight
    GROUPS = 3840 * (256 if eight else 64 if large else 16 if bulk else 1)
    STEP = 8 * GROUPS
    WINDOW = STEP + 256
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
    # D50 is the control. D40/30/25/20 are the faster time bases.
    profiles = [(4, d) for d in (50, 40, 30, 25, 20)] if large else BULK_PROFILES if bulk else PROFILES
    if fast:
        # Both clocks use the full 8 MiB grant. Include the previous 4 s
        # mode as a control for the 1 s, 12 ns group cadence.
        profiles = [(4, 20), (1, 15)]
    if rolling:
        assert eight and not fast
        profiles = [(1, d) for d in (40, 38, 37, 36, 20, 19, 18, 17, 16, 15)]
    for seconds, divisor in profiles:
        # The .pxstream transport stores four words per raw group. The NI
        # two-input reader sees two words per input per raw group.
        if turns and not (fast or rolling):
            seconds = 4
        n = (seconds*1250000000 + divisor*GROUPS - 1)//(divisor*GROUPS)
        if rolling:
            # The live test spans two laps plus three ordinary transfers
            # at every clock. Its length is independent of wall time.
            n = (2*SPAN + 3*STEP + STEP - 1)//STEP
        result, fields = model.program(divisor, 1, 2048, 4160)
        assert result[1:] == (divisor, 4, (0, 1, 2, 3))
        assert [fields[k] for k in (0x70, 0x220, 0x280, 0x2cc)] == [1, 16, 1, 2]
        progress = (n+1)*STEP
        assert (SPAN < progress < (8 if large else 3)*SPAN) if turns else progress < SPAN
        plan = bulk_positions(n, STEP, WINDOW) if turns else [(i*STEP, i*STEP) for i in range(n)]
        if rolling:
            plan = rolling_positions(2, 3, STEP, WINDOW)
            assert len(plan) == 77
            n = len(plan)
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
            plan = allocation(q, 2*GROUPS, 2)
            assert plan[1] == ("supplied", WINDOW)
            if bulk:
                assert plan == [("allocated", 8388608 if eight else 2097152 if large else 524288), ("supplied", WINDOW), ("format", 2, 2)], plan
            q.bus.update({0x2109c: progress, 0x210a0: 0, 0x210a4: 0, 0x210a8: 0, 0x201a0: 5})
            return q
        selected = {0, 1, n//2, n-2, n-1}
        for bit in range(22, 28):
            boundary = (1 << bit)//STEP
            selected.update(k for k in (boundary-1, boundary, boundary+1) if 0 <= k < n)
        digest, calls = sha256(), 0
        if turns:
            for i,(pos, pace) in enumerate(plan):
                if pos != pace:
                    selected.update(range(i-2,i+5))
            selected.update((len(plan)-2, len(plan)-1))
        for i in range(len(plan)) if full else sorted(selected):
            # Allocate a fresh instance before the fixture heap fills.
            # Each sees identical rate settings and a fixed live cursor.
            if calls%(96 if large else 256) == 0:
                q = configured()
                gc.collect()
            pos, pace = plan[i]
            start = pos//4
            if turns:
                written = pace + WINDOW + 4096 + 64
                assert pos % SPAN <= SPAN-WINDOW and written-pos < SPAN-4096
                q.bus.update({0x2109c: written, 0x210a0: 0})
            ops = fetch(WINDOW, points=2*GROUPS, columns=2, records=2, index=0, bulk_turn=turns, rolling_turn=rolling,
                        slot_bytes=SPAN, window=(q, start, start+2*GROUPS), acquiring=True)["ops"]
            writes = [(k, v) for op, k, v in ops if op == "W"]
            assert len(ops) == 29 and writes == [
                (0x24818, 512), (0x24800, 1), (0x24800, 512),
                (0x2101c, 0), (0x21020, SPAN), (0x21018, pos % SPAN),
                (0x24800, 4), (0x24800, 0), (0x24810, WINDOW), (0x24800, 256),
                (0x21088, 16), (0x24800, 0), (0x24800, 512), (0x21088, 32)
            ], (divisor, i, writes)
            digest.update(json.dumps(writes, separators=(",", ":")).encode("ascii"))
            calls += 1
        assert calls == (len(plan) if full else len(selected))
        evidence.append(dict(seconds=seconds, divisor=divisor, limit=len(plan), groups=n*GROUPS,
                             slotBytes=SPAN, setup=[(hex(k), hex(v)) for k, v in expected],
                             fetches=calls, inputPoints=2*GROUPS, creditBytes=WINDOW,
                             operations=calls*29, fetchWriteSHA256=digest.hexdigest()))
        if turns:
            evidence[-1].update(logicalBlocks=n, rollovers=n*STEP//SPAN, retainedBytes=n*STEP)
        if rolling:
            unique = 2*SPAN + 3*STEP
            del evidence[-1]["seconds"], evidence[-1]["logicalBlocks"]
            evidence[-1].update(rollovers=2, groups=unique//8, retainedBytes=unique,
                                groupPeriodPS=divisor*800, resetWindowGrid=True)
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
    parser.add_argument("--bulk", action="store_true", help="check large DMA blocks and faster dividers")
    parser.add_argument("--turns", action="store_true", help="check four seconds including duplicated heads and tails")
    parser.add_argument("--large", action="store_true", help="check 2 MiB DMA allocations and 4 s rollover seeks")
    parser.add_argument("--eight", action="store_true", help="check fixed 8 MiB mappings across board turns")
    parser.add_argument("--fast", action="store_true", help="check D20 and D15 on 8 MiB windows")
    parser.add_argument("--rolling", action="store_true", help="check D40/38/37/36 and D20 through D15 with the Live window grid")
    parser.add_argument("--verify", type=Path, help="replay all windows and compare the saved receipt")
    args = parser.parse_args()
    if args.rolling and args.fast:
        parser.error("choose either the Live or finite grid")
    args.eight = args.eight or args.fast or args.rolling
    result = verify(args.root, args.all or args.verify is not None, args.bulk or args.turns or args.large or args.eight,
                    args.turns or args.large or args.eight, args.large or args.eight, args.eight, args.fast, args.rolling)
    encoded = json.dumps(result, indent=2, sort_keys=True, allow_nan=False) + "\n"
    if args.verify is not None:
        if args.verify.read_bytes() != encoded.encode():
            raise SystemExit("NI slow-clock receipt differs")
        print(sum(row["fetches"] for row in result["profiles"]), "reads match the NI slow-clock receipt")
    else:
        print(encoded, end="")
