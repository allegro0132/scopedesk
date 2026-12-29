#!/usr/bin/env python3
"""Recheck short Live display fits on the four saved v292 probe runs.

Use 24 disjoint frames per input, length and segment. Frame lengths
overlap each other. The continuous data simulate a fit opportunity, not
the arming cadence or acceptance of a driver receipt.
"""

import argparse
import io
import json
from pathlib import Path
from statistics import median
import subprocess

import numpy as np

from .verify_buffer_interleave import GROUPS, segments
from .verify_probe_series import local, require

POINTS = (4096, 16384, 65536)
FRAMES = 24
FS = 2.5e9


def pilot(x):
    # Estimate the carrier on earlier samples, before all the test frames.
    n = 262144
    require(n < GROUPS-FRAMES//2*max(POINTS), "pilot overlaps a frame")
    a = x[:n]
    fft = abs(np.fft.rfft((a-a.mean())*np.hanning(n), n=4*n))
    k = int(np.argmax(fft[4:])+4)
    require(95e6 < k*FS/(4*n) < 105e6, "no independent PCIe carrier")
    a, b, c = np.log(fft[k-1:k+2])
    require(a+c < 2*b, "ambiguous carrier")
    return (k + .5*(a-c)/(a+c-2*b))*FS/(4*n)


def projection(raw, corrected, hz):
    require(len(raw) == len(corrected) and np.isfinite(corrected).all(), "samples")
    n = len(raw)
    z = np.exp(-2j*np.pi*hz*np.arange(n)/FS)
    x = (raw-raw.mean())*z
    y = (corrected-corrected.mean())*z
    db, drift = [], []
    for w in (np.ones(n), np.hanning(n), np.blackman(n)):
        def measure(v):
            p = v*w
            carrier = abs(p.sum())
            image = abs(p[::2].sum()-p[1::2].sum())
            require(carrier > w.sum()/8 and image > 0, "missing carrier or image")
            return carrier, image/carrier
        a, r = measure(x)
        b, s = measure(y)
        db.append(float(20*np.log10(r/s)))
        drift.append(abs(float(b/a)-1))
    require(min(db) >= 3 and max(drift) < .01, "mirror or carrier check")
    return min(db), max(drift)


def analyze(raw, output, connected, results):
    stream = io.BytesIO(output)
    groups = np.frombuffer(raw, dtype="<i2").reshape(GROUPS, 4)
    for ch in (0, 1):
        x = (groups[:, 2*ch:2*ch+2].reshape(-1) >> 6).astype(float)
        f = pilot(x) if ch == connected else None
        for size in POINTS:
            bucket = results[size]
            for j in range(FRAMES):
                header = stream.readline(80)
                fields = header.decode("ascii").split()
                require(header.endswith(b"\n") and len(fields) == 4 and
                        list(map(int, fields[:3])) == [ch, size, j], "frame identity")
                mode = fields[3]
                require(mode in ("raw", "single", "prior") and (mode != "prior" or j >= 2),
                        "invalid correction source")
                if f is None:
                    require(mode == "raw", "correction on open input")
                    bucket["open"] += 1
                    continue
                bucket["signal"] += 1
                if mode != "raw":
                    start = GROUPS + (j-FRAMES//2)*size
                    sample = x[start+80:start+size-80]
                    corrected = np.frombuffer(stream.read(8*(size-160)), dtype="<f8")
                    bucket[mode].append(projection(sample, corrected, f))
    require(not stream.read(1), "trailing sample data")


def summary(rows):
    if not rows:
        return dict(accepted=0)
    gains, deviations = zip(*rows)
    return dict(accepted=len(rows), minimumDB=round(min(gains), 3),
                medianDB=round(median(gains), 3), maxCarrierChangePct=round(100*max(deviations), 4))


def replay(decoder, last):
    data = {p: dict(open=0, signal=0, single=[], prior=[]) for p in POINTS}
    for number, _, j, raw in segments(last):
        process = subprocess.run([str(decoder), "--live-prior"], input=raw,
                                 stdout=subprocess.PIPE, timeout=45, check=True)
        analyze(raw, process.stdout, j//4 if number != 1 else None, data)
    summary_rows = []
    for n, row in data.items():
        require(row["open"] == 40*FRAMES and row["signal"] == 24*FRAMES, "input counts")
        summary_rows.append(dict(points=n, openRaw=row["open"], connected=row["signal"],
                                 single=summary(row["single"]), additional=summary(row["prior"])))
    require(sum(len(row["prior"]) for row in data.values()) > 0, "no additional verified frames")
    return dict(captureVersion=292, framesPerSegment=FRAMES, overlapAcrossLengths=True,
                independentPilotPoints=262144, weights=["rectangular", "Hann", "Blackman"],
                minAcrossWeights=True, hardwareTimingTest=False, results=summary_rows)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("last", type=Path, help="fourth v292 probe session")
    parser.add_argument("--decoder", type=Path, default=Path("build/ScopeDesk/live-ref/interleave"))
    args = parser.parse_args()
    print(json.dumps(replay(local(args.decoder.absolute()), args.last.absolute()), indent=2, allow_nan=False))
