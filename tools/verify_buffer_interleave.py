"""Recheck v292 P6139B series against the offline Swift Buffer decoder.

Reads one local four-round sequence. Verified raw samples go to the
decoder's stdin. Returned display pages and FFTs stay in RAM. Print
only per-input metrics, with no paths, binding IDs or waveform data.
"""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
from uuid import UUID

import numpy as np

from . import verify_paired as pair
from .verify_interleave import spectrum
from .verify_probe_series import read, require, local

GROUPS = 2_639_936
PAGE = 120_000
MARGIN = 40


def check(decoder, raw):
    proc = subprocess.run([str(decoder), "--buffer-pages", "-"], input=raw, stdout=subprocess.PIPE,
                          check=True, timeout=45)
    result = proc.stdout
    meta0, meta1, _ = result.split(b"\n", 2)
    start = len(meta0) + len(meta1) + 2
    reports = [s.decode() if s.startswith(b"raw ") else json.loads(s) for s in (meta0, meta1)]
    active = [i for i, row in enumerate(reports) if type(row) is dict]
    expected = 2 * (GROUPS - 2 * MARGIN)
    require(len(result) == start + 8 * expected * len(active), "invalid corrected page count")
    arrays = [[], []]
    for lo in range(0, GROUPS, PAGE):
        n = 2 * (min(lo + PAGE, GROUPS - MARGIN) - max(MARGIN, lo))
        for ch in active:
            arrays[ch].append(np.frombuffer(result, dtype="<f8", count=n, offset=start))
            start += n * 8
    require(start == len(result), "trailing data")
    for ch in active:
        y = np.concatenate(arrays[ch])
        x = (np.frombuffer(raw, dtype="<i2").reshape(-1, 4)[:, 2*ch:2*ch+2] >> 6).reshape(-1)
        require(len(y) == expected and np.isfinite(y).all(), "invalid corrected values")
        # Raw, interleaved FFT of a held-out region. The sample rate here
        # is nominal. No lane estimator or Swift phase parameter is reused.
        sample = x[GROUPS//2:GROUPS//2 + 131072].astype(float)
        z = np.fft.rfft((sample - sample.mean()) * np.hanning(len(sample)))
        hz = float(np.argmax(np.abs(z)[2:]) + 2) * 2.5e9 / len(sample)
        require(95e6 <= hz <= 105e6, "no independently identifiable PCIe reference")
        window = []
        for q in (1, 3):
            lo = 2*(GROUPS*q//4 + MARGIN)
            count = 2*(GROUPS//4 - 2*MARGIN)
            # Every 65536-sample window lies within a validation quarter.
            block = 65536
            n = count//block*block
            window.append((x[lo:lo+n], y[lo-2*MARGIN:lo-2*MARGIN+n]))
        before, after = (spectrum(np.concatenate(v)[:, None], hz) for v in zip(*window))
        delta = before["imageDBc"][0] - after["imageDBc"][0]
        ratio = after["peakCode"][0]/before["peakCode"][0]
        require(delta > 3 and abs(ratio-1) < .01, "independent image or carrier check failed")
        row = reports[ch]
        require(abs(row["frequencyHz"]/hz-1) < 0.001, "frequency changed")
        reports[ch] = {"nominalHz": round(row["frequencyHz"], 3),
                       "oddEvenGain": round(row["pair"]["oddOverEven"], 7),
                       "skewPS": round(row["pair"]["skewPS"], 3),
                       "imageBeforeDBc": round(before["imageDBc"][0], 3),
                       "imageAfterDBc": round(after["imageDBc"][0], 3),
                       "carrierRatio": round(ratio, 6)}
    return reports


def segments(last):
    """Verify all four linked captures, yielding only sample arrays matching their digests."""
    wiring = ("open", "same-a0-b1-10x", "split-a0-b1-10x", "swap-a0-b1-10x")
    session = last.name
    bindings = None
    for number in range(4, 0, -1):
        require(str(UUID(session)).upper() == session, "invalid session directory")
        root = last.parent / session
        note = read(root / "paired-probes.json")
        path = local(root / "AB.pxjoint")
        frames = []
        with path.open("rb") as f:
            source = pair.header(f.read(pair.HEADER), burst=True)["source"]
            f.seek(0)
            report = pair.verify(f, retain=frames)
        if bindings is None:
            bindings = source["bindings"]
        require(source["bindings"] == bindings == note["bindings"] and
                report["registryIDs"] == note["registryIDs"] and
                report["referenceTicks"] == note["referenceTicks"] and
                report["version"] == note["version"] == 292 and
                report["jointPass"] == note["round"] == number and
                report["frontPresets"] == [1000, 1000] and report["triggerInput"] == "A1" and
                note["declaredWiring"] == wiring[number-1] and note["bandwidthMHz"] == 20 and
                note["externalInputs"] == ([] if number == 1 else ["A0:10x", "B1:10x"]) and
                note["command"] == "desk-p6139b-pair" and note["pfiOutputRequested"] is False and
                note["dataSHA256"] == [r["dataSHA256"] for r in report["summaries"]] and
                len(frames) == 8, "source or binding mismatch")
        for j, raw in enumerate(frames):
            require(len(raw) == 8 * GROUPS and
                    hashlib.sha256(raw).hexdigest() == note["dataSHA256"][j//4][j%4], "sample digest")
            yield number, wiring[number-1], j, raw
        if number > 1:
            session = note["previousSession"]


def replay(decoder, last, require_all=False):
    result = []
    for number, wiring, j, raw in segments(last):
        if j == 0:
            result.insert(0, {"declaredWiring": wiring, "channels": []})
        for ch, data in enumerate(check(decoder, raw)):
            name = "AB"[j//4] + str(ch)
            connected = number > 1 and name in ("A0", "B1")
            require(type(data) is str or connected, "incorrect acceptance on open input")
            if require_all and connected:
                require(type(data) is dict, f"unresolved clock, round {number} {name} segment {j%4+1}")
            result[0]["channels"].append({"input": name, "segment": j % 4 + 1, "result": data})
    return {"captureVersion": 292, "source": "PCIe clock, 10x probes, 1 Vpp DC, 1 MOhm, 20 MHz",
            "nominalSampleRate": 2500000000, "fft": "65536 Blackman, validation quarters 2 and 4",
            "hardwareClockAdjusted": False, "runs": result}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("last", type=Path, help="Source folder for round four")
    parser.add_argument("--decoder", type=Path, default=Path("build/ScopeDesk/live-ref/interleave"))
    parser.add_argument("--require-all", action="store_true",
                        help="also require verified correction on all 24 connected segments")
    args = parser.parse_args()
    report = replay(local(args.decoder.absolute()), args.last.absolute(), args.require_all)
    print(json.dumps(report, indent=2, allow_nan=False))
