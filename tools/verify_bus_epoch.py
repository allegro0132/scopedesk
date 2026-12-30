#!/usr/bin/env python3
"""Check uninterrupted bidirectional PXI_Trig0 receipts without exporting IDs.

Port-local counters may have an arbitrary initial difference. Only an integer
sum over both directions removes that constant. There is no symmetry or ADC
aperture assumption, and no sub-cycle sample alignment claim.
"""
import argparse
import json
from pathlib import Path

from verify_live_bus import audit, require

SIDES = ("source", "listener")


def reduce_series(batches):
    require(len(batches) >= 2, "at least two complete batches")
    batches = sorted(batches, key=lambda d: d["arms"][0]["sourceCycle"]["beganUS"])
    first = batches[0]
    fixed = {first[k]["port"]: first[k] for k in SIDES}
    require(len(fixed) == 2, "pair identity")
    history = {port: [] for port in fixed}
    last = {}
    released = 0
    switches = arms = events = 0
    sending = None
    for batch in batches:
        current = {batch[k]["port"]: batch[k] for k in SIDES}
        require(current == fixed and batch["diagnostic"] and batch["bandMHz"] == first["bandMHz"],
                "same pair, binding and front-end bandwidth required")
        port = batch["source"]["port"]
        switches += int(sending is not None and sending != port)
        sending = port
        for row in batch["arms"]:
            require(row["hit"] and not row["cancelled"] and not row["partial"], "incomplete pair")
            require(min(row[k+"Cycle"]["beganUS"] for k in SIDES) >= released, "overlapping sessions")
            released = max(row[k+"Cycle"]["publishedUS"] for k in SIDES)
            for k in SIDES:
                identity = batch[k]["port"]
                n, h = row[k+"Cycle"]["ordinal"], [int(v,0) for v in row[k+"Header"]]
                if identity in last:
                    ordinal, ref, slots = last[identity]
                    require((n-1,h[14]) == (ordinal,ref), "missed arm, stale reference or wrong binding")
                    source, count = divmod(h[25],1 << 32)
                    require(not h[24] and source == (2 if slots == 2 else 0) and count in (0,slots),
                            "wrong predecessor depth")
                last[identity] = n, row[k+"REF"], batch["segments"]
            for key in (("First","REF") if batch["segments"] == 2 else ("REF",)):
                history[port].append(row["listener"+key]-row["source"+key])
                events += 1
            arms += 1
    require(switches > 0, "both directions required")
    directions = []
    for port, ticks in sorted(history.items()):
        require(ticks, "empty direction")
        directions.append(dict(sourcePort=port, records=len(ticks),
                               changes=sum(x != y for x, y in zip(ticks,ticks[1:])),
                               rangeTicks=max(ticks)-min(ticks)))
    low, high = (sum(f(values) for values in history.values()) for f in (min,max))
    return dict(batches=len(batches), handoffs=len(batches)-1, directionSwitches=switches,
                arms=arms, recordsPerCard=events, directions=directions,
                sumTicks=[low,high], sumPS=[6400*low,6400*high],
                samplePhaseMeasured=False, oneWayLatencyMeasured=False)


def series(docs):
    for doc in docs:
        audit(doc)
    return reduce_series(docs)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("receipts", type=Path, nargs="+")
    args = parser.parse_args()
    print(json.dumps(series([json.loads(path.read_bytes()) for path in args.receipts]), indent=2))
