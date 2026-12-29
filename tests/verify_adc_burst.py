#!/usr/bin/env python3
"""Independent A/C burst replay and known two-lane carrier errors."""
import math
import random
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"tools"))
import verify_adc_burst as ac


def lanes(f, ratio, ps, step, fixed=False, drift=0, jump=0):
    rng = random.Random(0x5160)
    result = [[], []]
    for j in range(ac.N):
        angle = 0 if fixed else rng.uniform(-math.pi, math.pi)
        a = .97+rng.random()*.06
        for k in range(2):
            delay = k*(step*400+ps+(jump if j >= 512 else 0))
            level = 235*a*(ratio+(drift if j >= 512 else 0) if k else 1)
            row = []
            for n in range(24):
                t = angle + math.tau*f*(n/1250+delay*1e-6)
                x = -29+12*k+level*math.cos(t)+3.0*math.sin(2*t+.4)+5.1*math.cos(3*t-.7)
                row.append(round(x+rng.gauss(0, .85)))
            result[k].append(ac.adc.center(row))
    return result


def main(folder):
    b = ac.adc.read(folder/"burst.bin.json")
    m = ac.adc.read(folder/"map.bin.json")
    out = ac.verify(b, m)
    assert out["repeatable"] and not out["trimsApplied"] and not out["calibrationVerified"]
    for ch in out["channels"]:
        assert abs(ch["dmaOddOverEven"]-1) < .0001 and abs(ch["dmaOddMinusEvenPS"]) < .05
    native = ac.adc.read(folder/"burst.bin.fit.json")
    assert native["state"] == "repeatable" and not native["trimsApplied"]
    assert not native["calibrationVerified"] and len(native["channels"]) == 2
    for p, q in zip(native["channels"], out["channels"]):
        for key in ("channel", "fifoPositions", "dmaPositions"):
            assert p[key] == q[key]
        for key in ("dmaOddOverEven", "dmaOddMinusEvenPS"):
            assert abs(p[key]-q[key]) < 2e-5
        assert len(p["groups"]) == 4
        for measured, expected in zip(p["groups"], q["groups"]):
            for key, value in expected.items():
                assert abs(measured[key]-value) < 2e-5, (key, value, measured[key])
    print("Native and independent estimators agree for both core pairs and all eight groups")
    fixtures = b["burst"]["pages"]
    n = 0

    def bad():
        nonlocal n
        try:
            ac.unpack(b["burst"], b["screen"])
        except ValueError:
            n += 1
        else:
            raise AssertionError("corrupt FIFO burst accepted")

    for k in (0, 1, 62, 63, 64, 126, 127):
        saved = fixtures[k]
        fixtures[k] = fixtures[(k+1) % len(fixtures)]
        bad()
        fixtures[k] = saved
        for j in range(7):
            saved["words"][j] ^= 1
            bad()
            saved["words"][j] ^= 1
        r = saved["frames"][k % 8]
        for key in ("armed", "done", "atUS", "writes"):
            r[key] ^= 64
            bad()
            r[key] ^= 64
        r["raw"][23] ^= 1
        bad()
        r["raw"][23] ^= 1
    for k in range(16, 20):
        for j in (0, 32):
            b["burst"]["words"][k] ^= 1 << j
            bad()
            b["burst"]["words"][k] ^= 1 << j
    assert ac.verify(b, m) == out

    for step, gain, skew, f in ((-1, 1.013, -9, 193.716), (1, .988, 12, 191.845),
                                 (1, 1.0009, .72, 195.39), (-1, .9991, -.54, 193.699)):
        rows = lanes(f, gain, skew, step)
        for odd in (False, True):
            p = dict(fifoPositions=[0, 1], dmaPositions=[int(not odd), int(odd)], cores=[0, 1],
                     secondCoreSampleStep=step, channel=0, frequencyMHz=f, ratio=gain, phaseResidualPS=skew)
            q = ac.channel(rows, p)
            assert q["repeatable"] and all(abs(g["frequencyMHz"]-f) < .01 for g in q["groups"])
            assert abs(q["dmaOddOverEven"]-(gain if odd else 1/gain)) < .00025
            assert abs(q["dmaOddMinusEvenPS"]-(skew if odd else -skew)) < .25
    for kwargs in (dict(fixed=True), dict(drift=.01), dict(jump=4)):
        x = lanes(f, gain, skew, step, **kwargs)
        result = ac.channel(x, p)
        assert not result["repeatable"] and "dmaOddOverEven" not in result
    p["secondCoreSampleStep"] = -step
    assert not ac.channel(rows, p)["repeatable"]
    rows[0][0] = [0]*24
    assert ac.block(rows[0][:256], rows[1][:256], step) is None
    print(f"ADC burst replay: {n} damaged pages/headers rejected, 8 known gain/skew cases, "
          "order, insufficient phase diversity, drift and lost signal passed")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
