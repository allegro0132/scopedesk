#!/usr/bin/env python3
"""Read and fit a disconnected ADC burst and a separate core-map receipt.

No device access. Every 24-sample observation has its own origin and DC.
All times below assume 1250 MS/s per core. No write codes are generated.
"""
import argparse
import cmath
import json
import math
import statistics
from pathlib import Path

if __package__:
    from . import verify_adc_balance as adc
else:
    import verify_adc_balance as adc

check, integer, mean, norm = adc.check, adc.integer, adc.mean, adc.norm
N = 1024
SHOTS = 256


def unpack(b, screen):
    d = b["envelope"]
    check(adc.identity(d) == adc.identity(screen) and d["afterOrdinal"] == screen["afterOrdinal"]
          and d["round"] == screen["round"]+1 and screen["allSlotsCandidate"] is True, "burst binding")
    h = b["words"]
    a, z = adc.split(h, 20)
    check(h[:16] == d["words"] and (a[16], z[16]) == (1, 128)
          and (a[17], a[18], z[18]) == (N, 16*N, 400*N) and len(b["pages"]) == 128, "burst envelope")
    check(d["frames"][5]["atUS"] <= a[19] <= z[19] <= z[9]-600, "burst window")
    rows = [[] for _ in range(4)]
    previous, writes, clipped = a[19], 0, 0
    for j, page in enumerate(b["pages"], 1):
        w, frames = page["words"], page["frames"]
        adc.split(w, 7)
        check(len(frames) == 8 and w[:4] == h[:3]+[(128 << 32) | j] and
              w[4] == frames[0]["atUS"] | (frames[-1]["atUS"] << 32)
              and w[5] == (1 << 32) | 3200, "page ID")
        low = high = 0
        for row in frames:
            t = integer(row["atUS"], previous, z[19])
            check(rows[0] or t == a[19], "first timestamp")
            previous = t
            armed = integer(row["armed"], 0, 0xfffffffe)
            done = integer(row["done"], 0, 0xfffffffe)
            check(armed & 3 and done & 2 and len(row["raw"]) == 96, "burst FIFO")
            n = integer(row["writes"], 4, 5 if armed & 3 == 1 else 4)
            writes += n
            for x in [t, armed, done, n, *row["raw"]]:
                low = (low+integer(x, 0, 0xfffffffe)) & 0xffffffff
                high = (high+low) & 0xffffffff
            codes = [((v & 1023) ^ 512)-512 for v in row["raw"]]
            clipped += sum(x in (-512, 511) for x in codes)
            for k in range(4):
                rows[k].append(adc.center(codes[k::4]))
        check(w[6] == low | (high << 32), "page sums")
    check(previous == z[19] and writes == z[17], "burst totals")
    return rows, clipped


def dot(a, b):
    return sum(x*y for x, y in zip(a, b))


def basis(f):
    """Symmetric time origin makes even and odd functions orthogonal.

    Remove the second and third harmonics first. The final two vectors
    give unbiased fundamental quadratures for this three-harmonic model.
    """
    vectors, dual = [], []
    a = [math.tau*f*(k-11.5)/1250 for k in range(24)]
    for order in (3, 2, 1):
        for fn in (math.cos, math.sin):
            v = adc.center([fn(order*t) for t in a])
            for u in vectors:
                proj = dot(u, v)
                v = [x-proj*y for x, y in zip(v, u)]
            n = norm(v)
            check(n > 1e-6, "rank of tone fit")
            vectors.append([x/math.sqrt(n) for x in v])
            if order == 1:
                dual.append([x/n for x in v])
    return vectors, dual


def frequency(x, y):
    # Summed 24x24 Gram matrix. Every shot is projected separately
    # without assuming phase coherence between FIFO arms.
    cols = list(zip(*(x+y)))
    gram = [[dot(u, v) for v in cols] for u in cols]

    def score(f):
        return sum(sum(a*dot(row, q) for a, row in zip(q, gram)) for q in basis(f)[0])

    best = max(range(378, 397), key=lambda i: score(i/2))/2
    lo, hi = best-.5, best+.5
    for _ in range(29):
        delta = (hi-lo)/3
        if score(lo+delta) < score(hi-delta):
            lo += delta
        else:
            hi -= delta
    return (lo+hi)/2


def relation(a, b, f, direction):
    aa, bb = sum(abs(z)**2 for z in a), sum(abs(z)**2 for z in b)
    ab = sum(u.conjugate()*v for u, v in zip(a, b))
    if min(aa, bb, abs(ab)) < 1e-6:
        return None
    # Orthogonal regression: neither lane is a noiseless reference.
    ratio = (math.hypot(aa-bb, 2*abs(ab))+(bb-aa))/(2*abs(ab))
    step = direction*math.tau*f/2500
    delta = cmath.phase(ab*cmath.exp(-1j*step))
    return ratio, delta*1e6/(math.tau*f), abs(ab)/math.sqrt(aa*bb)


def block(x, y, direction):
    check(len(x) == len(y) == SHOTS and direction in (-1, 1), "fit group")
    if any(norm(row) < 24*16**2 for row in x+y):
        return None
    f = frequency(x, y)
    co, si = basis(f)[1]
    a, b = ([complex(dot(row, co), -dot(row, si)) for row in lane] for lane in (x, y))
    level = [abs(z) for z in a+b]
    if min(level) < max(16, .7*max(level)):
        return None
    observed = relation(a, b, f, direction)
    if observed is None:
        return None
    ratio, residual, coherence = observed
    coverage = max(abs(mean([(z/abs(z))**k for z in a])) for k in (1, 2, 3, 4))
    fraction = min(adc.fit(row, f)[1]/norm(row) for row in x+y)
    if not (abs(f-193.7) <= 3 and .8 <= ratio <= 1.2 and abs(residual) <= 100
            and coherence >= .995 and coverage <= .65 and fraction >= .90):
        return None
    return dict(frequencyMHz=f, ratio=ratio, phaseResidualPS=residual, coherence=coherence,
                phaseConcentration=coverage, minFundamentalFraction=fraction,
                minimumPeakCode=min(level), maximumPeakCode=max(level))


def channel(rows, pair):
    u, v = pair["fifoPositions"]
    groups = [block(rows[u][j:j+SHOTS], rows[v][j:j+SHOTS], pair["secondCoreSampleStep"])
              for j in range(0, N, SHOTS)]
    result = dict(channel=pair["channel"], cores=pair["cores"], fifoPositions=[u, v],
                  dmaPositions=pair["dmaPositions"], groups=groups, repeatable=False)
    if not all(groups):
        return result
    freq = [r["frequencyMHz"] for r in groups]
    ratios = [r["ratio"] for r in groups]
    skew = [r["phaseResidualPS"] for r in groups]
    ratio, residual = mean(ratios[:2]), mean(skew[:2])
    g, ps = mean(ratios[2:]), mean(skew[2:])
    # These are repeatability limits, never a traceable accuracy claim.
    stable = (max(freq)-min(freq) <= .1 and abs(mean(freq)-pair["frequencyMHz"]) <= 1
              and abs(ratio-pair["ratio"]) <= .025 and abs(residual-pair["phaseResidualPS"]) <= 25
              and all(abs(a-ratio) <= .002 and abs(b-residual) <= 2 for a, b in zip(ratios, skew)))
    result.update(trainingRatio=ratio, holdoutRatio=g,
                  trainingResidualPS=residual, holdoutResidualPS=ps,
                  ratioStdDev=statistics.stdev(ratios), residualStdDevPS=statistics.stdev(skew),
                  repeatable=stable)
    if stable:
        # The sign of a timing error follows the *physical* core,
        # irrespective of which one is earlier in a FIFO snapshot.
        odd = pair["dmaPositions"][1] % 2 == 1
        result.update(dmaOddOverEven=ratio if odd else 1/ratio,
                      dmaOddMinusEvenPS=residual if odd else -residual)
    return result


def verify(d, m):
    check(d["trimsApplied"] is False, "survey scope")
    s = d["screen"]
    short = adc.check_pair(s, m)
    out = dict(port=short["port"], toneCandidate=short["toneCandidate"], identified=short["identified"],
               assumedMSpsPerCore=1250, extraShots=0, repeatable=False, channels=[],
               calibrationVerified=False, trimsApplied=False)
    if "burst" not in d:
        check(not short["toneCandidate"], "missing burst")
        return out
    burst = d["burst"]
    rows, clipped = unpack(burst, s)
    guards, ok = adc.tone(burst["envelope"], extended=True)
    out.update(clippedCodes=clipped, extraShots=N, extraSamplesPerCore=24*N, guardToneCandidate=ok)
    if not (short["consistent"] and ok and not clipped):
        return out
    for ch, p in enumerate(short["pairs"]):
        q = adc.pair_check(guards, m["positions"], ch)
        if not q["consistent"] or q["secondCoreSampleStep"] != p["secondCoreSampleStep"]:
            out["channels"].append(dict(channel=ch, repeatable=False))
            continue
        out["channels"].append(channel(rows, p))
    out["repeatable"] = all(x["repeatable"] for x in out["channels"])
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("survey", type=Path)
    ap.add_argument("mapping", type=Path)
    ap.add_argument("--require-repeatable", action="store_true")
    args = ap.parse_args()
    try:
        result = verify(adc.read(args.survey), adc.read(args.mapping))
    except (OSError, IndexError, TypeError, KeyError, ValueError, ArithmeticError) as e:
        ap.error(str(e))
    print(json.dumps(result, indent=2, allow_nan=False))
    if args.require_repeatable and not result["repeatable"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
