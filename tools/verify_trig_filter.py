#!/usr/bin/env python3
"""Read six consecutive same-card TRIG trials, in acquisition order.

Each setting is first armed without CLK OUT, then with it. The unfiltered
setting brackets the filtered one. No IO or writes. This reports a change
in crossing behavior, not a measurement of filter gain or cutoff.
"""
import argparse
import json
from pathlib import Path

if __package__:
    from .verify_front_loop import binding, endpoint, grid, read
    from .verify_live_reference import _baseline, _header, require
else:
    from verify_front_loop import binding, endpoint, grid, read
    from verify_live_reference import _baseline, _header, require


def bracket(docs):
    require(len(docs) == 6, "need OFF/ON pairs for plain, filtered and plain TRIG")
    origin = binding(docs[0]["module"])
    mode = docs[2]["frontIO"]["reject"]
    require(mode in (1, 2), "unknown filter")
    level = docs[0]["levelMV"]
    require((mode == 1 and 750 <= level <= 1250) or
            (mode == 2 and -1250 <= level <= -750), "wrong polarity or level for contrast test")
    settings = previous = prior = None
    codes, trials, timings = {}, [], []
    first = None
    for i, d in enumerate(docs):
        a = endpoint(d)
        require(binding(d["module"]) == origin, "different module or service")
        driven, reject = i % 2 == 1, mode if i in (2, 3) else 0
        require(a["source"] == 1 and a["input"] == "TRIG" and not a["event"] and
                a["clockOut"] is driven and a["reject"] == reject and a["levelMV"] == level,
                "wrong route, sequence or threshold")
        require(len(d["receipts"]) == 1 and a["segmentsPerArm"] == 2 and a["points"] == 4096 and
                not a["holdoffUS"] and not d["hysteresisPercent"] and d["shortPretriggerPercent"] == 50,
                "expected one two-segment arm at default hysteresis and pretrigger")
        row = d["receipts"][0]
        w, lo, _ = _header(row)
        t = row["cycle"]
        require(t["publishedUS"]-t["leaseBeganUS"] <= d["seconds"]*1e6+2, "inconsistent lease duration")
        current = (w[0], lo[6], a["rising"], d["shortPretriggerPercent"])
        require(settings is None or current == settings, "firmware, TDC or edge changed")
        settings = current
        comparator = (w[5], row["activeMV"], row["rearmMV"])
        require(comparator == codes.setdefault(reject, comparator), "changed comparator or front offset")
        require(not previous or (row["ordinal"] == previous["ordinal"]+1 and
                previous["cycle"]["publishedUS"] < t["leaseBeganUS"] and w[14] == prior),
                "discontinuous trial order or wrong REF predecessor")
        if previous:
            _baseline(w, previous)
        else:
            first = row["ordinal"]
        previous = row
        hit = bool(a["hits"])
        prior = w[15] if hit else w[14]
        if not driven:
            require(not hit and a["waits"] == 1, "undriven TRIG fired")
            continue
        if hit:
            timings.append(row["spacingNS"])
        trials.append(dict(ordinal=row["ordinal"], reject=reject, hit=hit,
                           waitUS=row["waitUS"], spacingNS=row.get("spacingNS")))
    pattern = [t["hit"] for t in trials]
    expected = [True, False, True] if mode == 1 else [False, True, False]
    timing = grid(timings, 100) if timings else None
    aligned = bool(timing and timing["maximumAbsResidualNS"] <= 5)
    return dict(port=origin[4], firstOrdinal=first, lastOrdinal=previous["ordinal"],
                source="TRIG", stimulus="clk-out", filter="reject-hf" if mode == 1 else "reject-lf",
                rising=settings[2], levelMV=level, quietArms=3, driven=trials, timing=timing,
                expectedHits=expected, contrastObserved=pattern == expected and aligned,
                cutoffMeasured=False)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("trials", type=Path, nargs=6, help="six command receipts in order")
    ap.add_argument("--require-contrast", action="store_true", help="fail on inconclusive results")
    args = ap.parse_args()
    result = bracket([read(p) for p in args.trials])
    print(json.dumps(result, indent=2, allow_nan=False))
    if args.require_contrast:
        require(result["contrastObserved"], "expected differential TRIG response not established")


if __name__ == "__main__":
    main()
