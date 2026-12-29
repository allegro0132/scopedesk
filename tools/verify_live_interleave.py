"""Replay the native Live ADC fitter on verified, previously saved joint records.

Raw samples go to the test binary via stdin. The JSON contains only fit
statistics, without waveforms, device identifiers or user paths.
"""
import argparse
import json
from math import log10, pi, sin, cos, isfinite
from pathlib import Path
from statistics import median
from struct import iter_unpack
from subprocess import run

if __package__:
    from .verify_paired import verify, header, HEADER
else:
    from verify_paired import verify, header, HEADER


def require(ok, name):
    if not ok:
        raise ValueError(name)


def image(values, frequency=100e6):
    """Projection at f and fs/2-f on the same Hann-windowed samples."""
    n = len(values)
    omega = 2*pi*frequency/2.5e9
    carrier = spur = 0j
    for i, value in enumerate(values):
        require(isfinite(value), "invalid sample")
        z = value*(1-cos(2*pi*i/n))*complex(cos(i*omega), sin(i*omega))
        carrier += z
        spur += -z if i%2 else z
    require(abs(carrier) > n/8, "missing carrier")
    return 20*log10(max(1e-12, abs(spur)/abs(carrier)))


def window(executable, signal, channel, n):
    at = 8*((len(signal)//8-n//2)//2)
    require(at >= 0 and len(signal)%8 == 0 and channel in (0, 1), "geometry")
    view = memoryview(signal)[at:at+4*n].cast("I")
    raw = view[channel::2].tobytes()
    require(len(raw) == 2*n, "short record")
    fields, _, data = run([executable, "-"], input=raw, capture_output=True, check=True).stdout.partition(b"\n")
    if fields.startswith(b"raw "):
        require(not data, "unexpected samples")
        return dict(state=fields.decode())
    fit = json.loads(fields)
    actual = [x[0] for x in iter_unpack("<d", data)]
    original = [x[0] >> 6 for x in iter_unpack("<h", raw)]
    require(len(actual) == n-160 and fit["afterRMS"] < fit["beforeRMS"], "held-out quality")
    hz = fit.get("frequencyHz", 99.9967e6)
    return dict(state="corrected", beforeDBc=round(image(original[80:-80], hz), 3),
                afterDBc=round(image(actual, hz), 3), **fit)


def recording(file, binary):
    note = json.loads((file.parent/"paired-probes.json").read_bytes())
    require(note["version"] == 292 and note["bandwidthMHz"] == 20 and
            note["command"] == "desk-p6139b-pair" and note["inputOhms"] == 1000000 and
            note["rangeMVpp"] == 1000 and note["coupling"] == "DC" and
            note["pfiOutputRequested"] is False, "capture type")
    arrays = []
    with file.open("rb") as f:
        meta = header(f.read(HEADER), burst=True)
        f.seek(0)
        info = verify(f, retain=arrays)
    require(note["dataSHA256"] == [r["dataSHA256"] for r in info["summaries"]], "segment digests")
    require(len(arrays) == 8 and note["registryIDs"] == info["registryIDs"] and
            note["bindings"] == meta["source"]["bindings"] and note["referenceTicks"] == info["referenceTicks"]
            and info["version"] == 292 and info["jointPass"] == note["round"], "device or timing mismatch")
    values = []
    for k in range(8):
        ch = k//4
        for n in (4096, 16384, 65536):
            result = window(binary, arrays[k], ch, n)
            values.append(dict(segment=k%4+1, input=("A0", "B1")[ch], points=n, **result))
    return dict(round=note["round"], wiring=note["declaredWiring"], windows=values)


def summary(results):
    for rec in results:
        for n in (4096, 16384, 65536):
            rows = [v for v in rec["windows"] if v["points"] == n]
            ok = [v for v in rows if v["state"] == "corrected"]
            if ok:
                gain = [v["beforeDBc"]-v["afterDBc"] for v in ok]
                yield dict(wiring=rec["wiring"], points=n, accepted=len(ok),
                           medianImageReductionDB=round(median(gain), 2),
                           worstImageReductionDB=round(min(gain), 2))
            else:
                yield dict(wiring=rec["wiring"], points=n, accepted=0,
                           rawReasons=sorted(set(v["state"] for v in rows)))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("test_binary", type=Path)
    parser.add_argument("recordings", type=Path, nargs="+")
    parser.add_argument("--details", action="store_true")
    args = parser.parse_args()
    result = [recording(path, args.test_binary.resolve()) for path in args.recordings]
    print(json.dumps(result if args.details else list(summary(result)), indent=2, allow_nan=False))
