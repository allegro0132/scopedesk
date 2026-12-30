#!/usr/bin/env python3
"""Recompute a ScopeDesk disconnected calibration from its saved aggregates.

Reads only files named by the caller, never connects to a device and never
installs a calibration. Matching statistics do not prove file provenance,
present binding, cable state, DMA teardown or absolute input accuracy.
"""

import argparse
import json
import math
import plistlib
import re
import sys
from pathlib import Path
from statistics import median


def require(ok, what):
    if not ok:
        raise ValueError(what)


def integer(n, lower=0, upper=0xffffffff):
    return type(n) is int and lower <= n <= upper


def number(n):
    return type(n) in (float, int) and math.isfinite(n)


def same(actual, expected, label="report"):
    """Distinguish booleans, counters and physical values in decoded JSON."""
    if isinstance(expected, dict):
        require(type(actual) is dict and actual.keys() == expected.keys(), label + " fields")
        for k, v in expected.items():
            same(actual[k], v, label + "." + k)
    elif isinstance(expected, list):
        require(type(actual) is list and len(actual) == len(expected), label + " length")
        for i, v in enumerate(expected):
            same(actual[i], v, f"{label}[{i}]")
    elif type(expected) is float:
        require(number(actual) and abs(actual - expected) < 1e-8, label)
    else:
        require(type(actual) is type(expected) and actual == expected, label)


def binding(d):
    ids = [d[k] for k in ("switchID", "controller", "registryID", "serviceID")]
    require(len(d) == 6 and all(integer(n, 1, (1 << 64)-1) for n in ids) and len(set(ids)) == 4 and
            integer(d["port"], 0, 255) and d["port"] != 4 and
            re.fullmatch(r"[1-9][0-9]{0,2}:0:0", d["bdf"]) and int(d["bdf"][:-4]) < 256, "binding")


def band_key(mhz):
    require(type(mhz) is int and mhz in (20, 175, 300), "bandwidth")
    return {} if mhz == 20 else {"bandMHz": mhz}


def matching_band(row, band):
    same({k: row[k] for k in ("bandMHz",) if k in row}, band_key(band), "preset")


def check_order(rows, band):
    for i, row in enumerate(rows):
        matching_band(row, band)
        require(integer(row["ordinal"], 1, 0xfffffffe) and integer(row["reference"], 1, (1 << 61)-1)
                and (not i or (row["ordinal"] == rows[i-1]["ordinal"]+1 and
                               row["reference"] > rows[i-1]["reference"])), "acquisition order")


# Three shuffled repetitions at each of the three fit levels, then
# fifteen held-out measurements per input. Every second record is CH 1.
DC_TRAIN = (1, 5, 3, 5, 3, 1, 3, 1, 5)
DC_TEST = (3, 1, 4, 2, 5, 5, 2, 3, 4, 1, 4, 1, 5, 3, 2)
FIT = (-16, 0, 16, 0, 16, -16, 16, -16, 0)
NODES = (-16, -8, 0, 8, 16)
SCAN = (-16, -8, 0, 8, 16, 16, 8, 0, -8, -16, 0, 16, -8, 8, -16)


def dc(rows, ch):
    levels = {}
    values = []
    require(len(rows) == 24, "DC count")
    for i, (slot, row) in enumerate(zip(DC_TRAIN + DC_TEST, rows)):
        same([row[k] for k in ("slot", "input", "rising")], [slot, ch, i % 2 == 0], "DC step")
        nums = [row[k] for k in ("evenMV", "oddMV", "modelMV", "noiseMV", "driftMV")]
        require(all(map(number, nums)), "DC readings")
        even, odd, model, noise, drift = nums
        require(abs(model - 62.5*(slot-3)) < 2 and abs(levels.setdefault(slot, model)-model) < 1e-8 and
                max(abs(even-model), abs(odd-model)) < 20 and abs(odd-even) < 12 and
                0.08 <= noise <= 6 and 0 <= drift <= 8, "DC range")
        values.append((slot, even, odd))
    fit, test = values[:9], values[9:]

    def slope(f):
        def at(slot):
            return median(f(a, b) for s, a, b in fit if s == slot)
        return (at(5) - at(1)) / (levels[5]-levels[1])

    a, b = slope(lambda x, y: x), slope(lambda x, y: y)
    require(min(a, b) >= .88 and max(a, b) <= 1.12, "DC lane slopes")
    diff = slope(lambda x, y: y-x)
    ratio = (a+b+diff) / (a+b-diff)
    offset = median(y-x-diff*(x+y)/(a+b) for _, x, y in fit)
    require(abs(offset) <= 6 and abs(ratio-1) <= .06, "DC gain or offset")
    scale = math.sqrt(ratio)
    raw, adjusted, common = [], [], []
    for n in range(1, 6):
        pairs = [(x, y) for s, x, y in test if s == n]
        differences = [(y-offset/2)/scale - (x+offset/2)*scale for x, y in pairs]
        common.append(abs(median((x+y)/2-levels[n] for x, y in pairs)))
        require(common[-1] < 12 and all(abs(v) < 2 for v in differences), "held-out DC level")
        adjusted.append(median(differences))
        raw.append(median(y-x for x, y in pairs))

    def rms(xs):
        return math.sqrt(sum(x*x for x in xs)/5)

    return dict(input=ch, evenSlope=a, oddSlope=b, ratio=ratio, offsetMV=offset,
                maximumCommonErrorMV=max(common), beforeMV=rms(raw), afterMV=rms(adjusted))


def walk_mv(slew):
    # Empirical time walk of the 300 MHz internal falling transient only.
    dt = max(-.4, min(.15, -.35-.0105*slew))
    return max(-4., min(4., dt*slew))


def sample(row, step, source):
    sign = 1 if source["rising"] else -1
    same(row["source"], source, "step source")
    same(row["steps"], step, "DAC command")
    nums = [row[k] for k in ("evenMV", "oddMV", "beforeMV", "afterMV", "tableMV", "peerMV")]
    require(all(map(number, nums)), "step readings")
    even, odd, start, end, level, peer = nums
    mean = (even+odd)/2
    s = row.get("internalSample")
    walk = type(s) is dict and "slewMVPerNS" in s
    span = -30 <= mean-level <= 48 if walk else abs(mean-level) <= 30
    require(abs(level-step*2.5) < 1 and span and abs(even-odd) < 6 and
            abs(peer) < 15 and max(abs(start), abs(end)) < 160 and
            min((mean-start)*sign, (end-mean)*sign) > 4, "step shape")
    if "internalSample" in row:
        require(not source["rising"] and row.get("bandMHz") in (175, 300) and type(s) is dict and
                set(s)-{"slewMVPerNS","peakLeadPS"} == {"leadPS", "peakMV", "evenMV", "oddMV"} and integer(s["leadPS"], 48001, 79999)
                and s["leadPS"] % 20 == 0, "timing sample")
        a, b, peak = s["evenMV"], s["oddMV"], s["peakMV"]
        require(all(map(number, (a, b, peak))) and 0 <= peak <= 100 and abs(a-b) < 6 and
                ((a == even and b == odd) if peak < 8 else mean-peak-6 <= (a+b)/2 <= mean+6),
                "transient")
        direct = (a+b)/2
        require(("peakLeadPS" in s) == (walk and peak >= 8), "peak position")
        if walk:
            slew = s["slewMVPerNS"]
            if peak >= 8:
                require(integer(s["peakLeadPS"], 32000, 96800) and
                        -800 <= s["leadPS"]-s["peakLeadPS"] <= 3600, "peak proximity")
            require(row.get("bandMHz") == 300 and
                    number(slew) and abs(slew) <= 40 and (peak >= 8 or slew == 0) and
                    abs(direct-level) <= 30, "time walk")
            corrected = direct+walk_mv(slew)
            require(peak < 8 or mean-peak-6 <= corrected <= mean+6, "walk position")
            mean = corrected
        else:
            mean = direct
        require(abs(mean-level) <= 30, "timed level")
    return mean, mean-level


def fit_check(rows, source):
    require(len(rows) == len(FIT), "training length")
    residuals = [sample(row, step, source)[1] for row, step in zip(rows, FIT)]
    levels = [median(x for x, k in zip(residuals, FIT) if k == s) for s in sorted(set(FIT))]
    bias = median(residuals)
    shift = min(8, math.floor(abs(bias)/2.5+.5)) * (-1 if bias > 0 else 1)
    spread = max(abs(bias-x) for x in residuals)
    level = max(abs(bias-x) for x in levels)
    valid = abs(bias) <= 22.5 and abs(bias+2.5*shift) <= 2.5 and spread < 7 and level <= 4
    return dict(residualsMV=residuals, levelMediansMV=levels, medianMV=bias,
                maximumDeviationMV=spread, maximumLevelDeviationMV=level, withinBiasLimit=abs(bias) <= 22.5,
                withinSpreadLimit=spread < 7, withinLevelLimit=level <= 4, passed=valid), shift


def training(report):
    binding(report["module"])
    rows = report["points"]
    require(type(rows) is list and len(rows) == len(FIT), "training length")
    require(report["verifiedUnmap"] is True and report["savedCorrection"] is False and
            "timing" not in report and all("internalSample" not in p for p in rows), "diagnostic only")
    band = rows[0].get("bandMHz", 20)
    check_order(rows, band)
    source = rows[0]["source"]
    require(set(source) == {"input", "rising"} and integer(source["input"], 0, 1)
            and type(source["rising"]) is bool, "comparator")
    fit, _ = fit_check(rows, source)
    same(report["fit"], fit, "training")
    return dict(port=report["module"]["port"], bandwidthMHz=band, frames=len(rows),
                source=source, fit=fit, savedCorrection=False)


CONTROL_STEPS = (24, 22, 20, 24, 20, 22)


def controls(edge):
    if "timing" not in edge:
        return []
    return [v["point"] for v in edge["timing"]["controls"]]


def timing_profile(edge, source, band):
    rows = edge["points"]
    if "timing" not in edge:
        require(all("internalSample" not in p for p in rows), "unbound timing")
        return None
    t = edge["timing"]
    require(band in (175, 300) and not source["rising"] and type(t) is dict and
            set(t) == {"leadPS", "anchorMV", "controls", "coarse", "fine"}, "timing route")
    ps = t["leadPS"]
    require(len({"slewMVPerNS" in p["internalSample"] for p in rows}) == 1, "mixed timing")
    require(integer(ps, 48001, 79999) and ps % 20 == 0 and
            all(p["internalSample"]["leadPS"] == ps for p in rows), "lead")
    stable = []
    require(type(t["controls"]) is list and len(t["controls"]) == len(CONTROL_STEPS), "control length")
    for c, step in zip(t["controls"], CONTROL_STEPS):
        v = c["point"]
        require(set(c) == {"peakMV", "point"} and "internalSample" not in v and
                number(c["peakMV"]) and 0 <= c["peakMV"] <= 100, "control")
        _, residual = sample(v, step, source)
        if c["peakMV"] < 8:
            stable.append(residual)
    check_order(controls(edge)+rows, band)
    fit = rows[:len(FIT)]
    require(sum(p["internalSample"]["peakMV"] >= 8 for p in fit) >= 2, "missing transients")
    residuals, broad = [], []
    for p, step in zip(fit, FIT):
        residuals.append(sample(p, step, source)[1])
        broad.append((p["evenMV"]+p["oddMV"])/2-p["tableMV"])
        if step == 16 and p["internalSample"]["peakMV"] < 8:
            stable.append(broad[-1])
    require(len(stable) >= 2, "insufficient quiet controls")
    anchor = median(stable)
    require(number(t["anchorMV"]) and abs(t["anchorMV"]-anchor) < 1e-7 and abs(anchor) <= 22.5 and
            all(abs(x-anchor) < 4 for x in stable) and abs(median(residuals)-anchor) <= 4, "anchor")
    def score(xs):
        return math.floor(sum((x-anchor)**2 for x in xs)/len(xs)*1e6+.5)
    a, b = t["coarse"], t["fine"]
    require(type(a) is type(b) is list and len(a) == 161 and len(b) == 19 and
            all(integer(x, 0, 10**12) for x in a+b), "timing scores")
    center = 48000+200*a.index(min(a))
    require(ps == center-180+20*b.index(min(b)) and b[9] == min(a) and
            min(b) == score(residuals) <= 16000000 and
            min(b) < .85**2*score(broad), "timing score mismatch")
    return anchor


def choice(original, alternative, shift, neighbor, anchor=None):
    if median(map(abs, alternative)) >= median(map(abs, original)):
        return shift
    if anchor is not None:
        prior = median([anchor, median(original)-2.5*shift, median(alternative)-2.5*neighbor])
        if abs(prior+2.5*neighbor) >= abs(prior+2.5*shift):
            return shift
    return neighbor


def comparator(edge, source, band):
    same(edge["source"], source, "edge source")
    rows = edge["points"]
    nodes, schedule = NODES, SCAN
    if "exactStep" in edge:
        target = edge["exactStep"]
        require(type(target) is int and target in NODES and "timing" in edge and
                band in (175, 300) and source["rising"] is False, "exact calibration target")
        nodes, schedule = (target,), (target,)*9
    require(len(rows) == len(FIT)+3*len(schedule), "comparator count")
    if "exactStep" in edge and band == 300:
        require("slewMVPerNS" in rows[0]["internalSample"], "exact calibration slope")
    anchor = timing_profile(edge, source, band)
    fit, shift = fit_check(rows[:len(FIT)], source)
    require(fit["passed"], "comparator fit")
    bias = fit["medianMV"]

    def scan(n, shifts):
        errors, offsets = {t: [] for t in nodes}, {t: [] for t in nodes}
        for i, t in enumerate(schedule):
            center, residual = sample(rows[len(FIT)+n*len(schedule)+i], t+shifts[t], source)
            errors[t].append(center-2.5*t)
            offsets[t].append(residual)
        return errors, offsets

    # Test the neighboring DAC code, then select by median absolute
    # error. Only the final independent scan enters the reported score.
    original, _ = scan(0, dict.fromkeys(nodes, shift))
    neighbor = {t: shift+(1 if median(original[t]) < 0 else -1) for t in nodes}
    for t, value in neighbor.items():
        if abs(value) > 8:
            neighbor[t] = 2*shift-value
    alternative, _ = scan(1, neighbor)
    choices = {t: choice(original[t], alternative[t], shift, neighbor[t], anchor) for t in nodes}
    held, residual = scan(2, choices)
    worst = max(abs(median(v)) for v in held.values())
    require(all(abs(e) <= 7.5 for v in held.values() for e in v) and worst <= 3.75 and
            (abs(bias) < 5 or worst < abs(bias)*.75) and
            all(abs(median(residual[k])+2.5*choices[k]) < 4.75 for k in nodes), "held-out edge")
    return dict(source=source, biasMV=bias, deltaSteps=shift, maximumMedianErrorMV=worst,
                nodeSteps=list(choices.values()), nodeBiasMV=[median(residual[k]) for k in nodes],
                **({"measurementLeadPS": edge["timing"]["leadPS"]} if anchor is not None else {}),
                **({"exactStep": edge["exactStep"]} if "exactStep" in edge else {}),
                **band_key(band))


def temperature(data, device, sequence, through):
    require(len(data) == 12 and all(integer(q, 0, (1 << 64)-1) for q in data), "sensor words")
    lo = [q & 0xffffffff for q in data]
    hi = [q >> 32 for q in data]
    require(data[0] == 0x51600130 and data[1] == device["registryID"] and
            hi[2] == 0x54454d50 and lo[2] == sequence and integer(sequence, 1) and
            lo[3] == 0 and data[8] < 50000 and data[9] == 0x100000001 and lo[10] == 1 and
            hi[11] == through and lo[11] == 0x544d5031, "sensor header or restore")
    before, reply, last = lo[4], hi[4], lo[5]
    require(1 <= lo[6] <= 256 and hi[6] <= 256 and hi[7] <= 1 and
            lo[7] == 84 + lo[6] + hi[6] + hi[7] and
            not ((before | reply | last) & 0x40000000), "sensor transaction")

    def known(v):
        return v >> 8 in (0, 0x012a00)

    raw = last & 255
    if not known(before):
        require(hi[6] == hi[7] == reply == last == 0, "sensor skip")
        code = 2
    else:
        require(hi[6] >= 1 and hi[7] == 1 and data[8] >= 50, "sensor command")
        if reply != last or not known(last):
            code = 3
        elif hi[6] == 1 and before == last:
            code = 4
        else:
            code = 1 if 1 <= raw <= 125 else 5
    require(hi[3] == code and hi[5] == (raw if code == 1 else 0) and hi[10] == int(code == 1),
            "sensor result")
    result = ["reading", "unknownPort", "unknownData", "unchanged", "range"][code-1]
    out = dict(id=device, round=sequence, afterOrdinal=through, result=result, elapsedUS=data[8], words=data)
    if code == 1:
        out["celsius"] = raw
    return out


def compute(entry, band, full):
    """Independent reconstruction, in millivolts. Binding is historical."""
    band_key(band)
    require(set(entry) in ({"adc", "edges"}, {"adc", "edges", "temperature"}), "cache fields")
    adc, edges = entry["adc"], entry["edges"]
    ident = adc["id"]
    binding(ident)
    require(set(adc) == {"id", "boot", "tableSHA256", "readings"} and
            isinstance(adc["boot"], str) and adc["boot"] and
            re.fullmatch("[a-f0-9]{64}", adc["tableSHA256"]), "ADC provenance")
    rows = adc["readings"]
    require(type(rows) is list and len(rows) == 48 and type(edges) is list and
            len(edges) == (4 if full else 0), "measurement count")
    ordered = rows.copy()
    for edge in edges:
        require(set(edge)-{"timing"} == {"id", "boot", "tableSHA256", "source", "points"} and
                type(edge["points"]) is list and len(edge["points"]) == 54, "comparator fields")
        for key in ("id", "boot", "tableSHA256"):
            same(edge[key], adc[key], "comparator " + key)
        ordered.extend(controls(edge))
        ordered.extend(edge["points"])
    check_order(ordered, band)
    fits = [dc(rows[ch::2], ch) for ch in range(2)]
    comparators = [comparator(edge, dict(input=i//2, rising=(i % 2 == 0)), band)
                   for i, edge in enumerate(edges)]
    first, through = rows[0]["ordinal"], ordered[-1]["ordinal"]
    report = dict(adc=dict(id=ident, tableSHA256=adc["tableSHA256"], fits=fits, firstOrdinal=first,
                           lastOrdinal=rows[-1]["ordinal"], bandwidthMHz=band),
                  comparators=comparators, frontMVpp=1000, inputOhms=1000000, bandwidthMHz=band,
                  through=through, verifiedUnmap=True, writesToEEPROM=False,
                  externalAccuracyVerified=False, appliedToModule=False)
    if "temperature" in entry:
        pair = entry["temperature"]
        require(band == 20 and set(pair) == {"start", "end"} and len(pair["start"]) == 12, "sensor pair")
        seq = pair["start"][2] & 0xffffffff
        report["temperature"] = dict(start=temperature(pair["start"], ident, seq, first-1),
                                     end=temperature(pair["end"], ident, seq+1, through))
    return report


def lane_summary(row):
    before, after = row["beforeMV"], row["afterMV"]
    return {**{k: row[k] for k in ("input", "beforeMV", "afterMV", "ratio", "offsetMV")},
            "eligibleForDC": before-after > .04 and after < .85*before and after < .65}


def verify(entry, report):
    band, full = report["bandwidthMHz"], bool(report["comparators"])
    expected = compute(entry, band, full)
    if band == 20 and "bandwidthMHz" not in report["adc"]:
        del expected["adc"]["bandwidthMHz"]  # v328–349
    same(report, expected)
    return dict(port=expected["adc"]["id"]["port"], bandwidthMHz=band, frames=expected["through"]-expected["adc"]["firstOrdinal"]+1,
                lanes=[lane_summary(row) for row in expected["adc"]["fits"]],
                edges=[{k: row[k] for k in ("source", "biasMV", "maximumMedianErrorMV", "measurementLeadPS") if k in row}
                       for row in expected["comparators"]])


def unique(pairs):
    obj = dict(pairs)
    require(len(obj) == len(pairs), "duplicate field")
    return obj


def decode(data):
    require(type(data) is bytes and 0 < len(data) <= 131072, "record size")
    return json.loads(data, object_pairs_hook=unique)


def from_cache(cache, report):
    band, full = report["bandwidthMHz"], bool(report["comparators"])
    binding(report["adc"]["id"])
    port = report["adc"]["id"]["port"]
    suffix = f".MHz{band}" if band_key(band) else ""
    key = f"ScopeDesk.SelfCal.v1.{port}." + ("full" if full else "dc") + suffix
    require(key in cache, "requested module, preset or calibration is absent")
    return decode(cache[key])


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("report", type=Path, help="JSON from disconnected self-calibration, ADC calibration or nine-point edge training")
    src = p.add_mutually_exclusive_group(required=True)
    src.add_argument("--training", action="store_true", help="verify the nine steps from live-ref-fit-disconnected")
    src.add_argument("--evidence", type=Path, help="single cached calibration entry in JSON")
    src.add_argument("--preferences", type=Path, help="local ScopeDesk host plist containing the matching entry")
    args = p.parse_args()
    try:
        with args.report.open("rb") as f:
            report = decode(f.read(131073))
        if args.training:
            summary = training(report)
        elif args.preferences:
            require(args.preferences.stat().st_size <= 16 << 20, "preferences size")
            with args.preferences.open("rb") as f:
                entry = from_cache(plistlib.load(f), report)
        else:
            with args.evidence.open("rb") as f:
                entry = decode(f.read(131073))
        if not args.training:
            summary = verify(entry, report)
    except (ValueError, KeyError, TypeError, AttributeError, IndexError, ArithmeticError,
            RecursionError, OSError, plistlib.InvalidFileException) as exc:
        print("Calibration mismatch:", exc, file=sys.stderr)
        return 1
    print(json.dumps(summary, sort_keys=True, allow_nan=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
