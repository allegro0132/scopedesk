#!/usr/bin/env python3
"""Check only PXIeHost's offline trig-bnc command, never desk-trig-bnc or a user client.

The comparator reference uses typed calibration keys and algebra on decoded
numbers. It does not call the native planner, the Swift model or NI binaries.
"""
import argparse
import base64
import hashlib
from itertools import product
import json
import math
from pathlib import Path
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
from calibration_map import AC, DC, HIGH_Z, Key, layout, control_keys
from calibration_integrity import AREAS
from verify_calibration import validate

ROWS = {e.key: e.offset for e in layout()}
CONTROL = list(control_keys())


def position(field, selectors):
    [off] = [off for f, off, _, tags in CONTROL if f == field and tags == selectors]
    return off


class Reference:
    def __init__(self, report, card, ohms, mode, edge):
        self.table = validate(report, card, report["registryID"], report["version"])
        wide = ohms == HIGH_Z
        self.rise = edge == "rising"
        self.limit = 5000 if wide else 2500
        band = 300 if wide else 500
        coupling = DC if wide or mode == "dc" else AC
        span = self.limit * 2
        direction = 10280 if self.rise else 10171
        self.bound = {}
        offsets = {key: ROWS[Key(f, 2, 0, ohms, coupling, band, span)]
                   for f, key in zip((11, 12, 13), ("mid", "range", "zero"))}
        offsets.update(slope=position(114, {0xb0: 3, 0x40: float(ohms), 0x58: span / 1000}),
                       compensation=position(7, {0x38: 2, 0x58: 2.0 if wide else 20.0}),
                       delay=position(1, {0x38: 2, 0x70: direction}))
        for side, slot in (("low", 10469), ("high", 10470)):
            mk, sk = (position(10, {0x38: 2, 0x68: k, 0x70: direction, 0x78: slot}) for k in (0, 1))
            self.bound[side] = (mk, sk, self.read(mk, "I"), self.read(sk))
        self.scale = self.read(offsets["range"])
        mid = self.read(offsets["mid"], "I")
        gain = self.read(offsets["slope"])
        zero = self.read(offsets["zero"])
        dac = math.floor(mid + gain * zero + 0.5)
        bias = zero - (dac - mid) / gain
        self.center = 0.0 if mode == "ac" else bias
        self.model = dict(source="TRIG", applied=False, captureAvailable=False, sampledInput=False,
                          externalSignalVerified=False, slot=2, card=card, tableSHA256=report["sha256"],
                          tableVersion=report["version"], impedanceOhm=ohms, coupling=mode.upper(),
                          direction=edge, spanMV=span, bandwidthKeyMHz=band, rangeID=7 if wide else 10,
                          calibratedSpanV=self.scale, offsetV=bias, comparatorCenterV=self.center,
                          offsetDAC=dac, compensationDAC=self.read(offsets["compensation"], "I"),
                          offsetADCCalibrationKey=3, calibrationOffsets=offsets,
                          tdcMinimum=self.read(8044, "I"), tdcMaximum=self.read(8040, "I"),
                          tableDelayNS=self.read(offsets["delay"]) * 1e9)

    def read(self, offset, code="f"):
        return struct.unpack_from("<" + code, self.table, offset)[0]

    def point(self, mv, width):
        if abs(mv) > self.limit or width > self.limit + (mv if self.rise else -mv):
            return None
        distance = width or self.limit / 20
        lower = max(mv - distance, -self.limit) if self.rise else mv
        upper = mv if self.rise else min(mv + distance, self.limit)
        points = {}
        for side, value in (("low", lower), ("high", upper)):
            mk, sk, mid, slope = self.bound[side]
            relative = (value / 1000 - self.center) / self.scale
            if self.rise == (side == "low"):
                relative += -0.0275 if self.rise else 0.0275
            dac = min(4095, max(0, math.floor(mid + relative * slope + 0.5)))
            implied = self.center + (dac - mid) * self.scale / slope
            points[side] = dict(midKey=mk, slopeKey=sk, dac=dac, estimatedMV=implied * 1000)
        if points["low"]["estimatedMV"] >= points["high"]["estimatedMV"]:
            return None
        return points

    def preview(self, mv, width):
        request = self.point(mv, width)
        assert request
        trip, rearm = ("high", "low") if self.rise else ("low", "high")
        out = dict(self.model, **request, levelMV=mv, requestedWidthMV=width, defaultWidth=width == 0,
                   estimatedTripMV=request[trip]["estimatedMV"], estimatedRearmMV=request[rearm]["estimatedMV"])
        bounds, pairs = [], []
        for step, side in ((-1, "lower"), (1, "upper")):
            n = pair = mv
            while True:
                row = self.point(n + step, width)
                if row is None:
                    break
                if row[trip]["dac"] != request[trip]["dac"]:
                    out[side] = dict(levelMV=n + step, tripDAC=row[trip]["dac"],
                             estimatedTripMV=row[trip]["estimatedMV"])
                    break
                if n == pair and row[rearm]["dac"] == request[rearm]["dac"]:
                    pair += step
                n += step
            bounds.append(n)
            pairs.append(pair)
        out.update(sameTripMV=bounds, samePairMV=pairs)
        return out


def compare(got, expected, key):
    if type(expected) is dict:
        assert type(got) is dict and got.keys() == expected.keys(), (key, set(got) ^ set(expected))
        for k, v in expected.items():
            compare(got[k], v, key + "." + k)
    elif type(expected) is float:
        assert type(got) in (int, float) and math.isclose(got, expected, abs_tol=2e-11, rel_tol=1e-14), (key, got, expected)
    else:
        assert type(got) is type(expected) and got == expected, (key, got, expected)


def invoke(host, path, args, valid):
    run = subprocess.run([host, "trig-bnc", path, *map(str, args)],
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
    if valid:
        assert run.returncode == 0 and run.stdout, (args, run.returncode, run.stderr[:180])
        return json.loads(run.stdout)
    assert run.returncode > 0 and not run.stdout, (args, run.returncode, run.stdout[:40])


def poisoned(report, index, code, value):
    raw = bytearray(base64.b64decode(report["numeric"], validate=True))
    struct.pack_into("<" + code, raw, index, value)
    sums = report["actual"].copy()
    for i in (3, 5):
        section = AREAS[i]
        sums[i] = sum(raw[section.start:section.end]) & 65535
    return dict(report, actual=sums, expected=sums, numeric=base64.b64encode(raw).decode(),
                sha256=hashlib.sha256(raw).hexdigest())


def check(host, path, card, oracle):
    report = json.loads(path.read_bytes())
    cases = rejected = anchored = 0
    if oracle:
        assert oracle["sha256"] == report["sha256"]
    for ohms, mode, edge in product((50, HIGH_Z), ("ac", "dc"), ("rising", "falling")):
        ref = Reference(report, card, ohms, mode, edge)
        lim = ref.limit
        prefix = (card, ohms, mode, edge)
        requests = [(n, None) for n in (-lim, 1 - lim, -lim // 2, -40, -1, 0, 1, 40, lim // 2, lim - 1, lim)]
        requests += [(40, "auto"), (0, 25), (0, 250), (-100, 125), (100, 125), (0, lim),
                     (lim if ref.rise else -lim, 2 * lim)]
        for n, width in requests:
            args = (*prefix, n) if width is None else (*prefix, n, width)
            out = invoke(host, path, args, True)
            compare(out, ref.preview(n, width if type(width) is int else 0), str(args))
            if oracle and n == 40 and width is None:
                [anchor] = [a for a in oracle["sampleAt40mV"] if a["ohm"] == ohms
                            and a["rising"] == ref.rise and a["coupling"] == mode.upper()]
                compare(dict(levelMV=n, ohm=ohms, coupling=mode.upper(), rising=ref.rise,
                             bias=out["offsetDAC"], compensation=out["compensationDAC"],
                             lowDAC=out["low"]["dac"], highDAC=out["high"]["dac"],
                             calibratedSpanV=out["calibratedSpanV"], centerV=out["comparatorCenterV"],
                             offsetV=out["offsetV"], tableDelayNS=out["tableDelayNS"]), anchor, "NI")
                anchored += 1
            cases += 1
        for invalid in ((-1-lim,), (1+lim,), (0, -1), (0, 0), (0, lim+1), (0, "Auto"),
                        ("+1",), (0, "auto", "auto"), (-lim if ref.rise else lim, 1)):
            invoke(host, path, (*prefix, *invalid), False)
            rejected += 1
    args = [card, 1000000, "dc", "rising", 40]
    for i, value in enumerate(("B" if card == "A" else "A", 75, "DC", "rise", "0.1")):
        invoke(host, path, args[:i]+[value]+args[i+1:], False)
        rejected += 1
    ref = Reference(report, card, *args[1:4])
    o = ref.model["calibrationOffsets"]
    mutations = [dict(report, **{k: v}) for k, v in (("version", 89), ("version", 99999), ("sha256", "0"*64),
                 ("numeric", ""), ("count", 0), ("matched", 62), ("pageRestored", False),
                 ("registryID", "0x0"), ("pciRestored", False), ("failure", "incomplete"))]
    for index, code, value in ((o["zero"], "f", math.nan), (o["mid"], "I", 0), (o["range"], "f", -1),
                               (o["slope"], "f", math.inf), (o["compensation"], "I", 65536),
                               (8044, "I", 256), (o["delay"], "f", math.inf),
                               (ref.bound["high"][0], "I", 0), (ref.bound["low"][1], "f", 0)):
        mutations.append(poisoned(report, index, code, value))
    with tempfile.TemporaryDirectory() as tmp:
        bad = Path(tmp) / "bad.json"
        for obj in mutations:
            bad.write_text(json.dumps(obj))
            invoke(host, bad, args, False)
            rejected += 1
        bad.write_bytes(b" " * (1024**2 + 1))
        invoke(host, bad, args, False)
        rejected += 1
    return dict(card=card, version=report["version"], cases=cases, niAnchors=anchored, rejected=rejected)


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Do not disable assertions")
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("host", type=Path)
    p.add_argument("first", type=Path)
    p.add_argument("second", type=Path)
    p.add_argument("--oracle", type=Path, help="pinned NI 26.8 comparison with the same two calibration digests")
    opts = p.parse_args()
    runs = json.loads(opts.oracle.read_bytes())["runs"] if opts.oracle else None
    for card, path in zip("AB", (opts.first, opts.second)):
        match = [s for s in runs if s.endswith("-" + card)] if runs else []
        assert (len(match) == 1) if runs else not match
        print(json.dumps(check(opts.host.resolve(), path, card, runs[match[0]] if runs else None),
                         sort_keys=True), flush=True)
