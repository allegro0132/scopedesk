"""Audit the two stopped-board counter streams. No device or waveform access."""
import argparse
import json
from math import isclose
from pathlib import Path

FIELDS = ["page", "window", "part", "parts", "bytes", "masterUS", "issuedUS",
          "firstUS", "lastUS", "doneUS", "firstBytes", "lastBytes", "deferredSeek"]
WITNESS, SHORT, LARGE = 16640, 30976, 491776
PAGES = 106


def require(ok, message):
    if not ok:
        raise ValueError(message)


def check_timeline(rows, blocks, card):
    """Each index has one data window or two complementary physical reads."""
    depth = 60 if blocks else 689
    require(type(rows) is list and 2*depth <= len(rows) <= 2*depth+6, "physical read count")
    previous = peak = volume = intermediate = waits = part = window = 0
    widths, page_for, windows = [], [], []
    splits = [0, 0]
    for i, row in enumerate(rows):
        where = f"board {card} read {i}"
        require(type(row) is list and len(row) == len(FIELDS) and
                all(type(x) is int and 0 <= x < (1 << 64) for x in row), where)
        p, w, k, n, size, master, start, first, last, done, lo, hi, deferred = row
        require(w == window < 2*depth and k == part < n <= 2, where+" numbering")
        require(size in (WITNESS, SHORT, LARGE) and
                (size == WITNESS) == (window % depth == 0) and
                (size != LARGE or (blocks and n == 1)), where+" window")
        if k:
            require(size == widths[-1] and p == page_for[-1], where+" split")
        else:
            widths.append(size)
            page_for.append(p)
            splits[w//depth] += int(n == 2)
        part = (part+1) % n
        window += int(not part)
        require(0 < start < done and previous <= start and done-start <= master < 30000,
                where+" master")
        require(deferred <= 1 and (not deferred or size != WITNESS), where+" seek")
        previous = done
        peak = max(peak, master)
        volume += size
        waits += deferred
        if not lo:
            require(first == last == hi == 0, where+" absent sample")
            continue
        require(lo <= hi < size and start <= first <= last <= done, where+" counter bounds")
        intermediate += 1
        # Each reading brackets an actual bus access. first is the upper
        # endpoint of the first read, last the lower endpoint of a later read.
        # The hardware timestamps are truncated to whole microseconds.
        if hi > lo and last > first+1:
            windows.append((first+1, last))
    require(window == 2*depth and not part and max(splits) <= 3, "incomplete segment")
    for slot in (0, 1):
        region = slice(depth*slot, depth*(slot+1))
        types = widths[region]
        if blocks:
            require(types.count(SHORT) == 17 and types.count(LARGE) == 42, "block count")
            group = types.index(SHORT)-1
            require(types[1+group:18+group] == [SHORT]*17, "non-contiguous wrap group")
            counts = [1]*(1+group)
            counts += [17*(i+1)//10 - 17*i//10 for i in range(10)]
            counts += [1]*(42-group)
        else:
            counts = [13]*53
        expected = [slot*53+j+1 for j, count in enumerate(counts) for _ in range(count)]
        require(page_for[region] == expected, "page layout")
    return dict(transfers=len(rows), bytes=volume, observed=len(windows),
                maximumMasterUS=peak, intermediate=intermediate, blockTransfers=widths.count(LARGE),
                waitedSeeks=waits), windows, sum(splits)


def overlaps(a, b):
    """Sweep both interval endpoint sets, ending before starting on a tie."""
    events = sorted((x, k) for timeline in (a, b) for pair in timeline
                    for x, k in zip(pair, (1, -1)))
    active = both = 0
    durations = []
    for t, change in events:
        if active == 2:
            durations.append(t-both)
        active += change
        require(0 <= active <= 2, "overlapping transfers on one controller")
        if active == 2:
            both = t
    require(not active and all(x > 0 for x in durations), "intersection")
    return dict(overlappingPairs=len(durations), overlapUS=sum(durations),
                maximumOverlapUS=max(durations, default=0))


def verify(proof):
    require(proof["counterFields"] == FIELDS and len(proof["counters"]) == 2, "counter fields")
    ports = proof["ports"]
    require(len(ports) == 2 and all(type(p) is int and 0 <= p <= 255 and p != 4 for p in ports)
            and ports[0] != ports[1], "board selection")
    require(proof["restored"] is True and proof["archivedWaveform"] is False and
            proof["segments"] == 2 and type(proof["intervalDifferenceTicks"]) is int and
            abs(proof["intervalDifferenceTicks"]) <= 1 and
            proof["retainedBytes"] == [42238976]*2, "trigger or retained lengths")
    traces = proof["counters"]
    blocks = len(traces[0]) < 1378
    summaries, intervals, splits = zip(*(check_timeline(r, blocks, p) for r, p in zip(traces, ports)))
    require(list(splits) == proof["splitWindows"], "split counts")
    expected = {k: [s[k] for s in summaries] for k in summaries[0]}
    expected.update(overlaps(*intervals))
    first = min(r[0][6] for r in traces)
    require(first == 1, "shared epoch")
    expected.update(pageCount=PAGES, elapsedUS=max(r[-1][9] for r in traces)-first)
    reported = proof["transfers"]
    for key, value in expected.items():
        require(reported[key] == value and type(reported[key]) is type(value) and
                (not isinstance(value, list) or all(type(n) is int for n in reported[key])), key)
    rate = sum(expected["bytes"])/expected["elapsedUS"]
    require(type(reported["aggregateMBs"]) in (int, float) and
            isclose(reported["aggregateMBs"], rate, rel_tol=1e-12), "aggregate throughput")
    expected["aggregateMBs"] = rate
    return expected


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("receipt", type=Path)
    parser.add_argument("--require-overlap", action="store_true",
                        help="fail if there is no intersection of measured interior counts")
    args = parser.parse_args()
    try:
        data = verify(json.loads(args.receipt.read_bytes()))
        if args.require_overlap and not data["overlappingPairs"]:
            raise ValueError("no simultaneous counter progress observed")
    except (OSError, TypeError, ValueError, KeyError, IndexError, OverflowError) as error:
        parser.error(str(error))
    print(json.dumps(data, indent=2))
