"""Replay NI 26.8's readout at the unpublished v285 RAM window.

Only the recorded v285 pair identifies the stop. All inputs to the emulated
NI code, including status and cursor, are synthetic register responses.
"""
import json
from pathlib import Path
import sys

from trace_count_binding import Mapped, attributes, dmf_ids, setup, steady_timing
from trace_fetch import Settings
from trace_rate_chain import Board, SPAN, allocation, fetch
from trace_slow_sweep import bulk_positions


def verify(root):
    evidence = json.loads((Path(__file__).resolve().parents[1] / "docs/v285-ram.json").read_bytes())
    stop = evidence["stop"]
    assert stop["mode"] == "4s-400" and stop["controller"] == [0x13, 0x53]
    assert stop["card"] == "A" and stop["unmatchedWindow"] == 358
    dmf_ids(root)
    attributes(root)
    model = Mapped(root)
    model.connect()
    model.bind_sizes()
    model.bind_mode()
    _, sizes = Settings(root).compute(3, 1, True)
    assert sizes == (4, 2, 2)
    steady_timing(4)
    result, fields = model.program(25, 1, 2048, 4160)
    assert result[1:] == (25, 4, (0, 1, 2, 3))
    q = Board()
    counts, operations = setup(result, fields, sizes, board=q)
    assert len(operations) == 970 and counts == (3200, 3401)
    width, points = 1966336, 491520
    assert allocation(q, points, 2) == [("allocated", 2097152), ("supplied", width), ("format", 2, 2)]
    plan = bulk_positions(814, width - 256, width)
    assert len(plan) == 829
    pos, pace = plan[stop["unmatchedWindow"]]
    assert pos == pace and pos % SPAN == stop["seek"]
    assert stop["cursor"] - pos - width == stop["cursorLeadBytes"]
    q.bus.update({0x2109c: stop["cursor"], 0x210a0: 0, 0x210a4: 0, 0x210a8: 0, 0x201a0: 5})
    start = pos // 4
    pairs = []
    trace = None
    for a in (0x13, 0x53, 0x93, 0xd3):
        for b in (0x13, 0x53, 0x93, 0xd3):
            ops = fetch(width, points=points, columns=2, records=2, index=0, bulk_turn=True, slot_bytes=SPAN,
                        window=(q, start, start+points), acquiring=True, seek_status=a, seek_confirm=b)["ops"]
            assert len(ops) == 29
            reads = [v for op, k, v in ops if op == "R" and k == 0x21030]
            assert reads == [a, b]
            writes = [(k, v) for op, k, v in ops if op == "W"]
            assert writes[3:6] == [(0x2101c, 0), (0x21020, SPAN), (0x21018, stop["seek"])]
            assert [v for k, v in writes if k == 0x24810] == [width]
            assert trace is None or trace == writes
            pairs.append(reads)
            trace = writes
    return dict(virtual=True, hardwareWrites=0, version=285, ordinal=358, offset=pos, cursor=stop["cursor"],
                suppliedBytes=width, simulatedPairs=pairs, operationsPerRead=29, writeTrace=trace)


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit("usage: python tools/trace_ram_seek.py NI_DIRECTORY")
    print(json.dumps(verify(Path(sys.argv[1])), indent=2))
