#!/usr/bin/env python3
"""Cross-check disconnected PXIe-5160 tone and physical core receipts.

Uses no driver or device. No calibration coefficients are issued. The FIFO
sample clock and one-sample separation are hypotheses, not measurements of
absolute time, BNC bandwidth, or separate-card phase.
"""
import argparse
import cmath
import json
import math
import re
from functools import lru_cache
from pathlib import Path

if __package__:
    from .verify_front_loop import binding
else:
    from verify_front_loop import binding


def check(ok, field):
    if not ok:
        raise ValueError("invalid ADC " + field)


def integer(x, lo=0, hi=0xffffffff):
    check(type(x) is int and lo <= x <= hi, "field range")
    return x


def real(x):
    check(type(x) in (float, int) and math.isfinite(x), "finite value")
    return x


def close(a, b, tol=1e-8):
    return math.isclose(real(a), b, rel_tol=1e-9, abs_tol=tol)


def split(words, count):
    check(type(words) is list and len(words) == count, "header")
    for x in words:
        integer(x, 0, 2**64-1)
    return [x & 0xffffffff for x in words], [x >> 32 for x in words]


def identity(d):
    uid = binding(d["id"])
    check(re.fullmatch(r"[0-9a-fA-F]{64}", d["tableSHA256"]), "table hash")
    check(d["trimsApplied"] is False, "read-only evidence")
    return uid, d["tableSHA256"]


def mean(row):
    return sum(row)/len(row)


def center(row):
    mu = mean(row)
    return [x-mu for x in row]


def norm(row):
    return sum(x*x for x in row)


@lru_cache(maxsize=400)
def basis(mhz):
    a = [math.tau*mhz*(k-11.5)/1250 for k in range(24)]
    co = center([math.cos(v) for v in a])
    si = [math.sin(v) for v in a]
    return co, si, norm(co), norm(si)


def fit(row, mhz):
    """Phasor of a single real sinusoid with an independent free offset."""
    co, si, cc, ss = basis(mhz)
    u = sum(a*b for a, b in zip(co, row))
    v = sum(a*b for a, b in zip(si, row))
    return complex(u/cc, -v/ss), u*u/cc+v*v/ss


def frequency(rows):
    def score(f):
        return sum(fit(row, f)[1] for row in rows)
    grid = max(range(280, 501), key=lambda i: score(i/2))*50
    return max(range(max(14000, grid-25), min(25000, grid+25)+1),
               key=lambda i: score(i/100))/100


def slot(rows, summary, index):
    check(integer(summary["index"]) == index, "slot identity")
    signal = [center(row) for row in rows[2:6]]
    quiet = rows[:2]+rows[6:]
    dc = [mean(row) for row in quiet]
    noise = math.sqrt(sum(norm(center(row)) for row in quiet)/96)
    rms = math.sqrt(sum(norm(row) for row in signal)/96)
    rails = sum(x in (-512, 511) for row in rows for x in row)
    f = real(summary["peakMHz"])
    check(140 <= f <= 250 and close(f*100, round(f*100)), "frequency grid")
    # A rounded tie can resolve differently across math libraries. Require
    # equal power at the reported grid point even in that case.
    best = frequency(signal)
    fits = [fit(row, f) for row in signal]
    check(close(sum(v for _, v in fits), sum(fit(y, best)[1] for y in signal)), "frequency search")
    amps = [abs(z) for z, _ in fits]
    frac = [min(1, p/norm(row)) if norm(row) else 0 for (_, p), row in zip(fits, signal)]
    for field, expected in (("priorDC", mean(dc[:2])), ("recoveredDC", mean(dc[2:])),
                            ("controlRMS", noise), ("selectedRMS", rms)):
        check(close(summary[field], expected), field)
    for key, values in (("peaks", amps), ("explained", frac)):
        check(len(summary[key]) == 4 and all(close(a, b) for a, b in zip(summary[key], values)), key)
    check(integer(summary["clipped"]) == rails, "clipping")
    good = (not rails and abs(f-193.7) <= 3 and min(amps) >= max(16, 8*noise, .8*max(amps))
            and rms >= max(16, 8*noise) and min(frac) >= .95
            and max(abs(x-mean(dc)) for x in dc) <= max(5, 3*noise))
    check(summary["candidate"] is good, "candidate")
    return signal, good


def tone(d, *, extended=False):
    ids, _ = identity(d)
    words = d["words"]
    a, b = split(words, 16)
    rnd = integer(d["round"], 2 if extended else 1)
    tag = 0x41435431 if extended else 0x544f4e45
    check(words[:3] == [0x51600130, ids[2], (tag << 32) | rnd] and
          a[3] == 1 and b[3] == integer(d["afterOrdinal"]) and (a[4], b[4]) == (6, 8)
          and 206800 == b[5] <= a[5] == integer(d["elapsedUS"], 206800, 999999)
          and 336 <= a[6] <= 3072 and (b[6], a[7], b[7], b[8]) == (72, 70, 31, 0x088aaa22),
          "tone proof")
    for half in (a, b):
        check(12000 <= half[10] <= 28000 and 1 <= half[11] <= 65535, "tone bias")
    check(a[12] == b[12] in (0, 2) and a[13] == b[13] == 65535 and
          (a[14], b[14], a[15], b[15]) == (16, 24579, 3200, 1), "tone restore")
    rows = d["frames"]
    check(len(rows) == 8 and len(d["slots"]) == 4, "tone frame count")
    t, writes = 107800, 0
    raw = []
    for row in rows:
        t = integer(row["atUS"], t, a[5])
        armed = integer(row["armed"], 0, 0xfffffffe) & 3
        check(armed and integer(row["done"], 0, 0xfffffffe) & 2, "FIFO state")
        writes += integer(row["writes"], 4, 5 if armed == 1 else 4)
        check(len(row["raw"]) == 96, "FIFO depth")
        raw.append([((integer(v, 0, 0xfffffffe) & 1023) ^ 512)-512 for v in row["raw"]])
    check(writes == a[8] and rows[1]["atUS"]+600 <= a[9] <= rows[2]["atUS"]
          and rows[5]["atUS"]+600 <= b[9] <= rows[6]["atUS"]
          and t+97800 <= a[5], "source timing")
    lanes = [slot([row[k::4] for row in raw], d["slots"][k], k) for k in range(4)]
    valid = all(ok for _, ok in lanes)
    check(d["allSlotsCandidate"] is valid, "tone decision")
    return [samples for samples, _ in lanes], valid


def stats(rows, count):
    check(len(rows) == 4, "lane count")
    for s in rows:
        mu, rms = real(s["mean"]), real(s["rms"])
        check(-512 <= mu <= 511 and 0 <= rms <= 512, "code statistics")
        rails = integer(s["rails"], 0, count)
        # Check that the summary can be the first two moments of count
        # integer codes. The original DMA samples are not in the receipt.
        total = mu*count
        energy = (mu*mu+rms*rms)*count
        check(abs(total-round(total)) < 1e-6 and abs(energy-round(energy)) < 1e-5
              and (round(energy)-round(total)) % 2 == 0 and energy+.00001 >= rails*511*511
              and energy <= (512*511-mu)*count+.00001, "impossible ADC moments")
    return rows


def response(rows):
    if any(s["rails"] or s["rms"] > 16 for row in rows for s in row):
        return None
    before, up, down, after = [[s["mean"] for s in row] for row in rows]
    span = [a-b for a, b in zip(up, down)]
    j = max(range(4), key=lambda k: abs(span[k]))
    scale = abs(span[j])
    leak = max(abs(x) for k, x in enumerate(span) if k != j)
    drift = max(abs(a-b) for a, b in zip(before, after))
    base = (before[j]+after[j])/2
    a, b = up[j]-base, down[j]-base
    if (4 <= scale <= 192 and scale >= 4*leak and drift <= min(4, .25*scale)
            and a*b < 0 and abs(a+b) <= .25*scale):
        return dict(position=j, span=span[j], leak=leak, drift=drift)
    return None


def map_step(d, k, header, factory):
    r = d["receipt"]
    check(r["id"] == header["id"] and r["tableSHA256"] == header["tableSHA256"]
          and integer(r["step"]) == k+1, "step binding")
    w = r["words"]
    a, b = split(w, 32)
    core, delta = k//4, (0, 128, -128, 0)[k % 4]
    ordinal = integer(r["ordinal"], 1, 0xfffffffe)
    ticket = (0x53b0 << 48) | (ordinal << 16) | (0x245-k//8)
    check(w[:4] == [0x51600130, r["id"]["registryID"], (0x4d415031 << 32) | (k+1), ticket]
          and (a[4], b[4], a[5], b[5]) == (1, 1856, core, delta & 0xffffffff)
          and 1 <= a[6] < 100000 and b[6] == 91 and 16 <= a[7] == integer(r["fifoWrites"]) <= 20
          and b[7] == 4, "step header")
    change = int(delta != 0)
    for j in (8, 20):
        ready, polls, reads, selected = b[j+1], b[j+2], a[j+2], b[j+3] & 15
        check(selected == (b[11] & 15) <= 4 and a[j+3] == 0x6003
              and b[j+3] == 0xff00 | (change << (core+4)) | selected
              and (2 <= polls <= 129 if change else polls == 0)
              and a[j] == 156+change*11+3*polls and b[j] == 92+ready+reads <= 3072
              and 500 <= a[j+1] < 100000 and 202+12*change+4*polls <= ready <= 2600
              and reads == 46+change+polls, "trim transfer")
        for i, old in enumerate(factory):
            check(old < 1 << 30 and 128 <= old & 1023 <= 895, "trim range")
            new = old+(delta if i == core else 0)
            check((a[j+4+i], b[j+4+i]) == ((old, new) if j == 8 else (new, old))
                  and a[j+8+i] == 0x70007 and b[j+8+i] == (8*change if i == core else 0),
                  "trim select or restore")
    return stats(r["fifo"], 96), stats(d["dma"], 12288)


def mapping(d, after):
    identity(d)
    rows, positions = d["measurements"], d["positions"]
    check(len(rows) == 16 and len(positions) == 4, "number of steps")
    factory = split(rows[0]["receipt"]["words"], 32)[0][12:16]
    first = integer(rows[0]["receipt"]["ordinal"], 1, 0xffffffef)
    check(first > after, "overlapping or reversed diagnostics")
    series = []
    last = 0
    for i, row in enumerate(rows):
        check(row["receipt"]["ordinal"] == first+i and
              integer(row["reference"], 1, (1 << 61)-1) > last, "order")
        last = row["reference"]
        series.append(map_step(row, i, d, factory))
    unique = [set(), set()]
    complete = True
    for core, p in enumerate(positions):
        check(integer(p["core"]) == core, "core")
        for index, path in enumerate(("fifo", "dma")):
            result = response([row[index] for row in series[core*4:core*4+4]])
            if result is None:
                check(p.get(path) is None, "unverified lane")
                complete = False
                continue
            item = p[path]
            check(integer(item["position"]) == result["position"] and
                  all(close(item[k], result[k]) for k in ("span", "leak", "drift")), "step response")
            unique[index].add(item["position"])
        if complete:
            a, b = p["fifo"]["span"], p["dma"]["span"]
            complete = (a*b > 0 and abs(a-b) <= max(2, .25*abs(b))
                        and p["dma"]["position"]//2 == core//2)
    valid = complete and all(len(s) == 4 for s in unique)
    check(d["identified"] is valid, "position decision")
    return positions if valid else None


def pair_check(rows, positions, channel):
    ref, other = positions[2*channel:2*channel+2]
    fifo = [p["fifo"]["position"] for p in (ref, other)]
    dma = [p["dma"]["position"] for p in (ref, other)]
    # Training and holdout use disjoint shots. Never reuse the four-frame
    # frequency estimate from the original candidate screen here.
    u, v = (rows[j] for j in fifo)
    mhz = frequency(u[:2]+v[:2])
    hold_mhz = frequency(u[2:]+v[2:])
    step = math.tau*mhz/2500
    ratios, power = [], []
    for x, y in zip(u, v):
        a, p = fit(x, mhz)
        b, q = fit(y, mhz)
        check(min(abs(a), abs(b)) > 0, "zero common-frequency magnitude")
        ratios.append(b/a)
        power.extend((p/norm(x), q/norm(y)))
    phase = cmath.phase(mean(ratios[:2]))
    direction = 1 if phase >= 0 else -1
    residual = [cmath.phase(z*cmath.exp(-1j*direction*step))*1e6/(math.tau*mhz) for z in ratios]
    gains = [abs(z) for z in ratios]
    train, test = mean(residual[:2]), mean(residual[2:])
    base, observed = mean(gains[:2]), mean(gains[2:])
    # This is a route/ordering consistency check at one frequency. The
    # bounds are intentionally far looser than NI's ADC trim tolerances.
    consistent = (abs(mhz-193.7) <= 3 and abs(hold_mhz-mhz) <= 1 and min(power) >= .95
                  and all(.8 <= g <= 1.2 and abs(g-base) <= .04 for g in gains)
                  and all(abs(ps) <= 100 and abs(ps-train) <= 30 for ps in residual))
    return dict(channel=channel, cores=[ref["core"], other["core"]], fifoPositions=fifo,
                dmaPositions=dma, frequencyMHz=mhz, holdoutFrequencyMHz=hold_mhz,
                secondCoreSampleStep=direction if consistent else None,
                ratio=base, holdoutRatio=observed,
                phaseResidualPS=train, holdoutPhaseResidualPS=test, consistent=consistent)


def check_pair(t, m):
    check(identity(t) == identity(m), "same device, attachment and table required")
    p = mapping(m, t["afterOrdinal"])
    rows, valid = tone(t)
    pairs = [pair_check(rows, p, ch) for ch in (0, 1)] if p and valid else []
    return dict(port=t["id"]["port"], assumedMSpsPerCore=1250, toneCandidate=valid,
                identified=p is not None, pairs=pairs,
                consistent=len(pairs) == 2 and all(x["consistent"] for x in pairs),
                trimsApplied=False, calibrationVerified=False)


def read(path):
    def unique(keys):
        check(len(dict(keys)) == len(keys), "duplicate field")
        return dict(keys)
    return json.loads(Path(path).read_bytes(), object_pairs_hook=unique)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("tone", type=Path)
    ap.add_argument("mapping", type=Path)
    ap.add_argument("--require-pairs", action="store_true", help="also fail on a negative screen")
    args = ap.parse_args()
    try:
        result = check_pair(read(args.tone), read(args.mapping))
    except (OSError, IndexError, TypeError, ValueError, KeyError, ArithmeticError) as e:
        ap.error(str(e))
    print(json.dumps(result, indent=2, allow_nan=False))
    if args.require_pairs and not result["consistent"]:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
