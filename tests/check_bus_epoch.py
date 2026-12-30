#!/usr/bin/env python3
"""Exercise cross-session invariants after individual receipts are checked."""
import sys
from copy import deepcopy
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
from verify_bus_epoch import reduce_series


def batch(i):
    a = (i % 2) + 2
    b = 5-a
    def card(p):
        return dict(serviceID=500+p,port=p)
    d = dict(source=card(a), listener=card(b), diagnostic=True, bandMHz=20, segments=1)
    r = dict(hit=True, cancelled=False, partial=False)
    for side,port in (("source",a),("listener",b)):
        # An epoch mismatch greater than the exact integer range of Double.
        def t(j):
            return (2**57 if port == 2 else 5000) + 500000*j + 18*((j%2)+2 != port)
        r[side+"Cycle"] = dict(beganUS=1000*i, publishedUS=1000*i+50, ordinal=100*port+i)
        h = ["0x0"]*32
        h[14] = hex(t(i-1))
        h[25] = "0x1"
        r[side+"Header"] = h
        r[side+"REF"] = t(i)
    d["arms"] = [r]
    return d


series=[batch(i) for i in range(6)]
summary=reduce_series(series[::-1])
assert summary["sumTicks"]==[36,36] and summary["sumPS"]==[230400,230400]
assert not summary["oneWayLatencyMeasured"] and not summary["samplePhaseMeasured"]
for i in range(10):
    docs=deepcopy(series)
    tail=docs[-1]
    last=tail["arms"][0]
    if i==0: tail["source"]["serviceID"]+=1
    if i==1: del docs[2]
    if i==2: last["sourceCycle"]["ordinal"]+=1
    if i==3: last["listenerHeader"][14]="0"
    if i==4: last["listenerHeader"][25]="0x200000001"
    if i==5: last["sourceCycle"]["beganUS"]=4030
    if i==6: last["hit"]=False
    if i==7: tail["bandMHz"]=175
    if i==8: last["listenerHeader"][24]="0x40"
    if i==9: tail["diagnostic"]=False
    try:
        reduce_series(docs)
    except ValueError:
        continue
    raise AssertionError(i)
series[-1]["arms"][0]["listenerREF"]+=1
moved=reduce_series(series)
assert moved["sumTicks"]==[36,37] and moved["directions"][1]["changes"]==1
print("Live epoch handoff: large counters, role reversals, one tick and 10 corruptions passed")
