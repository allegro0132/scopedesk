"""Check explicit exports stopped during a four-read rollover."""
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_ring import FIXED, check_stream_order, control, inspect, point
from tools.verify_stream_budget import measure as budget
from tools.verify_stream_clock import measure as clock


def check(path, large=False, eight=False, fast=False):
    # No file-size copy. Compare every retained sample, including both seams.
    ordinal = 2 if fast else 4 if eight else 5
    seconds = 1 if fast else 4
    if fast:
        n, width, laps, req, div, speed, expiry = 38, 7864320, 1, 91, 15, 666666666, 1200000
        low, high = 668467200, 800000000
    elif eight:
        n, width, laps, req, div, speed, expiry = 38, 7864320, 1, 276, 20, 500000000, 4240000
        low, high = 2005401600, 2120000000
    elif large:
        n, width, laps, req, div, speed, expiry = 140, 1966080, 1, 1039, 20, 500000000, 4240000
        low, high = 2001469440, 2120000000
    else:
        n, width, laps, req, div, speed, expiry = 1099, 491520, 2, 1634, 50, 200000000, 4480000
        low, high = 800194560, 896000000
    useful = n-3*laps
    cycle = b"".join((i << 6).to_bytes(2, "little") for i in range(73))
    pattern = cycle*220
    pos = 0
    preview = []

    def accept(block):
        nonlocal pos
        start = pos % len(cycle)
        assert len(block) == 30720 and block == pattern[start:start+30720]
        pos += 30720

    cursors = []

    def observe(raw):
        cursors.append(point(FIXED.unpack_from(raw)[4:10], expiry, high))

    r, fields, stats = inspect(path, True, retained_block=accept, final_samples=preview.append,
                               observe_frame=observe if fast else None)
    if fast and r["probeVersion"] >= 290:
        setup = fields["RingFrontSetupUS"]
        # The recording is already validated. Alter only the final elapsed
        # time on a private copy to exercise both sides of the exact bound.
        for version, extra in ((289, 0), (r["probeVersion"], setup)):
            limit = expiry + 150000 + extra
            for total in (limit-1, limit):
                changed = dict(r, probeVersion=version, control=list(r["control"]))
                changed["control"][3] = total
                try:
                    control(changed, n, cursors[0], cursors[-1], stats)
                except ValueError as exc:
                    assert total == limit and str(exc) == "controller shutdown", exc
                else:
                    assert total < limit
        print("Per-version D15 controller limits checked with", setup, "us of actual setup")
    assert stats["frames"] == n and stats["matches"] == n-1-laps and stats["stoppedEarly"]
    assert stats["slotRollovers"] == laps and stats["duplicateReads"] == 2*laps
    assert stats["logicalWindows"]*30720 == pos == useful*width == stats["retainedBytes"]
    start = (pos-30720) % len(cycle)
    assert preview == [pattern[start:start+30976]]
    assert fields["RingLimit"] == req and fields["RingWindowBytes"] == width+256
    b, = budget(path, True)
    assert b["rollovers"] == laps and b["nominalBytesPerSecond"] == speed
    assert b["blockInterval"]["count"] == useful-1 and b["deadlineUS"] == expiry
    clock(path, n, r["sha256"], div)
    assert fields["RingRound"]==fields["RingClosed"]==ordinal and low<fields["RingPrevious"]<high
    old=dict(RingLimit=req,RingEarly=0,StreamCompleted=req,StreamStable=fields["RingPrevious"],RingClosed=ordinal-1,RingRound=ordinal-1)
    check_stream_order(old, fields, seconds, bulk=req)
    for bad in (dict(old, RingEarly=1), dict(old, RingClosed=ordinal-2), dict(old, StreamCompleted=req-1),
                dict(old, StreamStable=old["StreamStable"]%(1<<28)),
                dict(old, StreamStable=320500032, RingLimit=655, StreamCompleted=655)):
        try:
            check_stream_order(bad, fields, seconds, bulk=req)
        except (AssertionError, ValueError):
            continue
        raise AssertionError("invalid continuation")
    for previous, duration, limit in ((fields,seconds,req), (old,5-seconds,req), ({},4,1021), ({},4,407)):
        try:
            check_stream_order(previous, fields, duration, bulk=limit)
        except ValueError:
            continue
        raise AssertionError("mixed turn order")
    print("Explicit save,", n, "reads,", laps, "rollovers,", pos//2, "ADC codes and final look-ahead verified")


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("run without -O")
    assert sys.argv[2:] in ([],["--large"],["--eight"],["--fast"])
    check(Path(sys.argv[1]),"--large" in sys.argv,"--eight" in sys.argv,"--fast" in sys.argv)
