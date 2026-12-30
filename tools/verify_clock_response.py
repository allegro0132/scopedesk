#!/usr/bin/env python3
"""Audit the response of internal TDC intervals to one receiver DAC pilot.

Usage: verify_clock_response.py center.json first*.json --pilot pilot.json shifted*.json
Pass phase receipts first, followed by disjoint reports from both cards.
No adjustment command is generated. Internal phases include routing latency.
"""
import argparse
import json
from pathlib import Path
from verify_clock_pulse import audit, require, flatten

from math import fsum,cos,sin,hypot,atan2,tau,sqrt,isfinite

PERIOD = 400.0


def wrap(ps):
    return (ps+PERIOD/2)%PERIOD-PERIOD/2


def block(points):
    angles = [(p%PERIOD)*tau/PERIOD for p in points]
    x=fsum(map(cos,angles))/len(points)
    y=fsum(map(sin,angles))/len(points)
    result=hypot(x,y)
    # The mean of points evenly distributed around the unit circle is
    # numerically unstable. Never use it to choose a control direction.
    if result<1e-8:
        return dict(concentration=result)
    center=wrap(atan2(y,x)*PERIOD/tau)
    residual=[wrap(v-center) for v in points]
    return dict(phasePS=center,concentration=result,
                rmsPS=sqrt(fsum(r*r for r in residual)/len(residual)),
                maxPS=max(map(abs,residual)))


def characterize(points,clips):
    if not 1<=len(points)<=64 or not all(isfinite(x) for x in points) or not 0<=clips<=len(points):
        raise ValueError("bad detector readings")
    stats = block(points)
    stats.update(count=len(points),clipped=clips,qualified=False)
    if len(points)<32 or len(points)%4 or stats['concentration']<0.90 or clips:
        return stats
    chunk=len(points)//4
    groups=[block(points[i:i+chunk]) for i in range(0,len(points),chunk)]
    if not all(g['concentration']>=0.90 for g in groups):
        return stats
    stats["blocksPS"]=[g["phasePS"] for g in groups]
    peak=max(abs(wrap(v-stats["phasePS"])) for v in stats["blocksPS"])
    stats.update(envelopePS=peak,qualified=peak<=12 and stats["maxPS"]<=80)
    return stats


def compare(a,b):
    if not a.get('qualified') or not b.get('qualified') or a["count"]!=b["count"]:
        raise ValueError("unqualified detector packet")
    shift=wrap(b["phasePS"]-a["phasePS"])
    groups=[wrap(x-y) for x,y in zip(b["blocksPS"],a["blocksPS"])]
    swing=max(abs(wrap(x-shift)) for x in groups)
    return dict(phasePS=shift,blocksPS=groups,envelopePS=swing,count=a["count"],qualified=swing<=20)


def response(before,pilot):
    # The two local detector inputs are distinct. A shift of either
    # reference path is included in the measured relative interval.
    step=compare(before,pilot)
    if (not step["qualified"] or abs(abs(step["phasePS"])-100)>15
        or any(abs(wrap(x-(100 if step["phasePS"]>0 else -100)))>25 for x in step["blocksPS"])):
        raise ValueError("pilot response rejected")
    return step


def observe(controls, packets, step, qualification):
    summary = audit(controls, packets)
    require(summary["step"] == step and len(summary["sides"]) == 2, "incomplete pair")
    packets,paired = flatten(controls,packets)
    phases, first = [], []
    witnesses = []
    for side in summary["sides"]:
        rows = [p for p in packets if p["role"] == side["role"]]
        points = sorted((s for p in rows for s in p["samples"]), key=lambda s: s["index"])
        if qualification:
            # audit() has already checked all wire words, including this
            # sample. Do not mask a saturation by excluding the first one.
            require(len(points)>=33 and not points[0]["clipped"], "first pulse")
            first.append(points[0]["internalDelayPS"])
            points = points[1:]
        phases.append(characterize([s["internalDelayPS"] for s in points], side["clipped"]))
        witnesses.append((rows[0]["lower"], rows[0]["upper"], side["armEcho"], points[-1]["reference"], paired, side["txEcho"], side["protocol"]))
    difference = compare(*phases)
    require(difference["qualified"], "differential drift")
    return dict(qualificationPS=first, phase=phases, difference=difference,commonPulse=paired), witnesses


def analyze(before, pilot, qualification=False):
    center, x = observe(*before, 1, qualification)
    shifted, y = observe(*pilot, 2, qualification)
    for a, b, first, last in zip(before[0], pilot[0], x, y):
        require(all(a[k] == b[k] for k in ("id","role","zero","stepAS","tableSHA256","sessionUS"))
                and b["sequence"] == a["sequence"]+1 and b["previous"] == a["code"]
                and b["ordinal"] > a["ordinal"] and b["reference"] > first[3]
                and first[:3] == last[:3] and first[4:]==last[4:], "different epoch or calibration")
    source = compare(center["phase"][0], shifted["phase"][0])
    require(source["qualified"] and abs(source["phasePS"]) <= 12
            and all(abs(p) <= 20 for p in source["blocksPS"]), "source moved")
    receiver = response(center["phase"][1], shifted["phase"][1])
    change = response(center["difference"], shifted["difference"])
    require(receiver["phasePS"] * change["phasePS"] > 0, "conflicting response")
    return dict(center=center, pilot=shifted, sourceChange=source,
                receiverChange=receiver, relativeChange=change, periodPS=PERIOD,
                samplePhaseMeasured=False, externalSignalMeasured=False)


def load(files):
    control, *packets = [json.loads(p.read_bytes()) for p in files]
    return control, packets


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("center", nargs="+", type=Path)
    parser.add_argument("--pilot", nargs="+", required=True, type=Path)
    parser.add_argument("--qualification", action="store_true",
                        help="report the first validated pulse separately on both cards and at both settings")
    args = parser.parse_args()
    try:
        print(json.dumps(analyze(load(args.center), load(args.pilot), args.qualification), indent=2, allow_nan=False))
    except (KeyError, ValueError, TypeError, OverflowError, OSError) as e:
        parser.error(str(e))
