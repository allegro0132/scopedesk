"""Full-rate Topaz readout windows using real saved coordinates on an offline bus.

Only pre-existing event counts are inputs. The NI 26.8 routines from the
pinned local package perform the setup, allocation, seek and transfer.
No DriverKit, device I/O or actual host addresses are used.
"""
import json
from pathlib import Path
import sys

from trace_full_rate import build
from trace_capture import fetch
from trace_windows import allocation

PRE, POST, SPAN = 1280000, 1359936, 1 << 28
STEP, SIZE, COUNT = 30720, 30976, 688
KEEP = (PRE + POST) * 8


def seeks(segment, anchor):
    delta = int(segment["referenceMinusStart"])
    stop = int(segment["stopCount"]) * 64
    target = (delta * 8 - PRE) * 8
    assert 0 <= target <= SPAN - KEEP and target + KEEP <= stop <= SPAN
    assert target + 8 * (PRE - 1024) == anchor["firstGroup"] * 8
    begin = target & ~127
    # Align the final shorter increment down to the same bus boundary
    # regardless of the low reference bit. Retain precisely KEEP bytes.
    offsets = [begin + min(i * STEP, KEEP + 128 - SIZE) for i in range(COUNT)]
    assert offsets[-1] + SIZE <= stop
    assert target - begin in (0, 64)
    assert offsets[-1] + SIZE - target - KEEP in (64, 128)
    assert all(x % 128 == 0 for x in offsets)
    assert [x + SIZE - y for x, y in zip(offsets, offsets[1:])] == [256]*686 + [16256]
    start = anchor["seekBytes"]
    assert any(p <= start and p + SIZE >= start + 16640 for p in offsets)
    return offsets


def main():
    source = Path(__file__).resolve().parents[1] / "docs/v82-shared/v82-session.json"
    pair = json.loads(source.read_bytes())["sharedReference"]
    assert pair["verified"]
    tested = 0
    for role in ("source", "receiver"):
        for slot, (segment, anchor) in enumerate(zip(pair[role+"Events"]["segments"], pair[role+"Windows"])):
            positions = seeks(segment, anchor)
            q, setup = build(1, SPAN, POST, PRE)
            assert ("W", 0x20290, 160000) in setup and ("W", 0x20298, 170001) in setup
            assert allocation(q, 3840)[1] == ("supplied", SIZE)
            picks = {0, 1, 15, 16, 31, 32, 63, 64, 255, 256, 333, 334, 511, 512, 685, 686, 687}
            for bit in range(23, 28):
                cross = ((1 << bit) - positions[0]) // STEP
                if 0 <= cross < COUNT - 1:
                    picks.update([cross, cross + 1])
            for i in sorted(picks):
                first = positions[i] // 8
                out = fetch(SIZE, points=3840, records=2, index=slot, slot_bytes=SPAN,
                            window=(q, first, first+3840))
                ops = out["ops"]
                assert len(ops) == 29
                assert [(a, v) for op, a, v in ops if op=="W" and 0x21018 <= a <= 0x21020] == [
                    (0x2101c, slot*SPAN), (0x21020, (slot+1)*SPAN), (0x21018, slot*SPAN + positions[i])]
                assert ("W", 0x24810, SIZE) in ops and not any(op=="W" and a==0x20184 for op,a,_ in ops)
                tested += 1
            print(role, slot+1, positions[0], positions[-1], "operations", len(picks)*29)
    print(f"NI depth: {tested} completed-slot seeks, 4 x {COUNT} windows, {4*KEEP} retained bytes")


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit("usage: python tools/trace_depth.py NI_LINUX_DIRECTORY")
    main()
