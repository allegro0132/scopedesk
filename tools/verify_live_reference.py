#!/usr/bin/env python3
"""Audit disconnected Live REF self-tests and passive no-event runs.

No IOKit or board access. Reads only explicitly supplied CLI JSON. Uses the
two per-card scales in each receipt. It cannot certify an absolute BNC
calibration or the provenance of the input file.
"""

import argparse
import base64
import json
import math
from pathlib import Path
import struct
import sys


def require(condition, message):
    if not condition:
        raise ValueError(message)


def near(x, y):
    return math.isclose(x, y, rel_tol=1e-8, abs_tol=1e-7)


def _key(channel, rising, mv):
    require(type(channel) is int and channel in (0, 1) and type(rising) is bool and
            type(mv) in (int, float) and -250 <= mv <= 250 and mv % 2.5 == 0, "threshold")
    steps = int(abs(mv) / 2.5)
    side = channel | (int(not rising) << 1) | (int(mv < 0) << 2)
    if steps % 2:
        return 0xe000 | (steps << 3) | side
    n = steps // 2
    if n < 20:
        return 512 + 8*n + side
    if n % 10 == 0:
        return 1 + 8*(n//10-2) + side
    return 256 + 8*(n-20) + side


def _header(row):
    require(type(row["proof"]) is list and len(row["proof"]) == 32, "receipt length")
    proof = [int(v, 16) for v in row["proof"]]
    require(all(0 <= v < (1 << 64) for v in proof), "header")
    return proof, [v & 0xffffffff for v in proof], [v >> 32 for v in proof]


def quiet(document):
    """Check timing, 64-bit cursors and the absence of event/DMA activity."""
    d, rows, m = document, document["receipts"], document["module"]
    hold = d.get("hold", False)
    require(d["diagnostic"] is False and type(hold) is bool and d["verifiedUnmap"] is True and
            d["hits"] == 0 and type(rows) is list and 1 <= len(rows) <= 1000 and
            m["registryID"] > 0 and m["serviceID"] > 0, "passive operation")
    key = _key(d["input"], d["rising"], d["levelMV"])
    limit, period, grace, strides = (4000000, 6250, 20000, 152) if hold else (200000, 2500, 10000, 9)
    bound = strides * (1 << 28)
    waited = elapsed = maximum = 0
    config = None
    first = rows[0]["ordinal"]
    for i, row in enumerate(rows):
        p, lo, hi = _header(row)
        no_event = (row["triggered"] is False and row["pointsPerInput"] == row["reads"] == 0 and
                    row["signals"] == [] and row["diagnosticStepUS"] == 0 and
                    all(k not in row for k in ("reference", "tdcOffsetPS", "diagnosticSamples", "diagnosticScales")))
        require(no_event and lo[0] == 0x52454631 and hi[0] in ((3,) if hold else (2, 3)) and
                p[1] == m["registryID"] and 0 < first+i == row["ordinal"] < 0xffffffff, "identity")
        tiles = (p[2] >> 48) & 31
        ticket = (((0x5460 if hold else 0x5260) | tiles) << 48) | ((first+i) << 16) | key
        require(tiles in (1, 4, 16) and p[2] == ticket, "ticket")
        current = (p[0], tiles, p[5], p[6], p[14], p[27], p[31], row["activeMV"], row["rearmMV"])
        if config is None:
            config = current
        require(config == current and
                abs(row["activeMV"]-d["levelMV"]) < 2 and
                (row["activeMV"]-row["rearmMV"])*(1 if d["rising"] else -1) > 0 and
                0 < (lo[5] & 65535) < (lo[5] >> 16) < 4096 and
                60 <= (lo[6] & 65535) < (lo[6] >> 16) <= 200, "setup")
        require(p[3] == p[11] == hi[12] == p[22] == p[30] == lo[31] == 0 and
                not any(p[15:21]) and p[14] < 1 << 61 and p[23] == 0x300000001, "unexpected transfer")
        require(hi[6] == 0x7d7f and p[7] == 0x100000005 and lo[8] == 0xc03 and hi[8] in (32, 40) and
                lo[9] in (2, 0x3c076) and hi[9] == 0x46 and p[10] == 0x10df0003c076 and
                p[26] == 0x11df000010df and lo[27] > 0 and hi[27] == 2*lo[27]+8, "receiver")
        require(p[25] <= 1 and (p[24] == 0 or (p[25] == 0 and 64 <= p[24] < 152*(1 << 28) and not p[24] % 8)) and
                64 <= p[29] < bound and not p[29] % 8 and
                (p[13] == 0 or (p[29] <= p[13] < bound and not p[13] % 8)), "cursor")
        cancelled = row.get("cancelled", False)
        require(type(cancelled) is bool and p[21] == int(cancelled) and
                (hold and i+1 == len(rows) and lo[4] < limit if cancelled else limit <= lo[4] < limit+grace),
                "stop or expiry")
        require(lo[4] == row["waitUS"] and hi[4] == row["elapsedUS"] and 0 < p[28] < 40000 and
                1 <= lo[12] <= limit//period+2 and lo[4] >= p[28]+(lo[12]-1)*period and
                hi[31] > 0 and lo[4]+hi[31] <= hi[4] <= 1500000+(lo[4] if hold else 0), "timing")
        # Same measure as LiveRefHistory, excluding the initial arm command.
        waited += lo[4] - p[28]
        elapsed += hi[4]
        maximum = max(maximum, p[13], p[29])
    require(math.isfinite(d["seconds"]) and d["seconds"]*1000000 >= elapsed, "host duration")
    return dict(port=m["port"], channel=d["input"], rising=d["rising"], hold=hold,
                points=tiles*4096, firstOrdinal=first, lastOrdinal=first+len(rows)-1,
                waits=len(rows)-int(cancelled), cancelled=cancelled, hits=0,
                maximumCursorBytes=maximum, waitUS=waited, seconds=d["seconds"],
                waitingFraction=waited/(d["seconds"]*1000000))


def decode(document):
    """Return recomputed measurements along with two calibrated input arrays."""
    d = document
    require(d["diagnostic"] is True and d.get("hold", False) is False and
            d["verifiedUnmap"] is True and d["hits"] == len(d["receipts"]) == 1, "operation")
    row = d["receipts"][0]
    source, up = d["input"], d["rising"]
    require(type(source) is int and source in (0, 1) and type(up) is bool, "source")
    require(row["triggered"] is True and row.get("cancelled", False) is False and
            d["levelMV"] == (-40 if up else 40), "diagnostic trigger")
    n, ordinal = row["pointsPerInput"], row["ordinal"]
    require(n in (4096, 16384, 65536) and 0 < ordinal < 0xffffffff, "geometry")
    proof, lo, hi = _header(row)
    ticket = ((0x5360 | (n // 4096)) << 48) | (ordinal << 16) | ((0x244 if up else 0x242) + source)
    require(lo[0] == 0x52454631 and hi[0] in (2, 3) and proof[2] == ticket and
            d["module"]["registryID"] == proof[1] != 0 and d["module"]["serviceID"] > 0, "ticket")
    require(0 < (lo[5] & 65535) < (lo[5] >> 16) < 4096, "comparator codes")
    require(lo[3] == n // 2 and hi[3] == row["reads"] and hi[6] == 0x7fff and
            proof[7] == 1 << 32 | 10 and lo[8] == 0xc03 and hi[8] & 0x400 and
            not hi[8] & ~0x468 and lo[9] in (2, 0x3c076) and hi[9] == 0x46 and
            proof[10] == 0x10df0003c076 and proof[11] == 40 and proof[13] == 0,
            "receiver, completion or DMA count")
    require(lo[4] == row["waitUS"] and hi[4] == row["elapsedUS"] and
            1 <= lo[12] <= 81 and 0 < hi[12] < 50000 and 0 < lo[31] < 50000 and
            0 < proof[28] < 40000 and proof[28] + 500 * (lo[12]-1) <= lo[4] < 40000 and
            0 < lo[22] == row["diagnosticStepUS"] < 9000 and lo[22]+30000 <= lo[4] and
            hi[31] + lo[4] - 30000 <= hi[4] <= 1500000, "timing bounds")
    require(proof[21] >= 64 and proof[21] % 8 == 0 and proof[23] == 0x400000001 and
            proof[25] <= 1 and (not proof[24] or not proof[25]) and proof[24] % 8 == 0 and
            proof[26] == 0x11df000010df and proof[27] == 0x5000000023 and
            proof[29] == 0 and proof[30] == 1 and hi[31] == 255100,
            "front-end sequence or latch")
    tags = [v >> 61 for v in proof[16:21]]
    require(tags[0] == 2 and tags[-1] == 4 and sorted(tags[1:-1]) == [3, 5, 7], "event order")
    words = {v >> 61: v & ((1 << 61)-1) for v in proof[16:21]}
    start, ref, fine = words[2], words[3], words[5]
    dt = ref-start
    require(0 < start < ref == words[7] == row["reference"] == proof[15] and
            (not proof[14] or start-proof[14] >= 170001) and
            160000 <= dt and dt+170001 <= words[4] <= dt+170009 and
            dt+170001 <= lo[4]*200+512 and proof[21] <= dt*64, "reference or STOP count")
    require((fine >> 12)-ref == -19 or 0 <= (fine >> 12)-ref < 128, "TDC coarse counter")
    lower, upper = lo[6] & 65535, lo[6] >> 16
    require(60 <= lower < upper <= 200, "TDC endpoints")
    width = upper-lower
    time = (dt*16 + ((fine >> 8) & 15))*width - (min(max(fine & 255, lower), upper)-lower)
    middle, fraction = divmod(time, 2*width)
    ps = 800*fraction/(2*width)
    require(near(ps, row["tdcOffsetPS"]), "fractional time")

    def parts(position, length):
        written = words[4]*64
        span = 1 << 29
        require(0 <= position <= written-length and written-position <= span, "read bounds")
        return 1 + int(position % span + length > span)

    reads = parts((middle // 16 * 16-1024)*8, 16640)
    base = (middle-n//4)//16*128
    reads += sum(parts(base+i, 30976) for i in range(0, 4*n, 30720))
    require(reads == hi[3], "physical reads")
    samples = base64.b64decode(row["diagnosticSamples"], validate=True)
    require(len(samples) == n*4 and len(row["diagnosticScales"]) == len(row["signals"]) == 2, "length")
    inputs = [[], []]
    for group in struct.iter_unpack("<hhhh", samples):
        require(all(v & 63 == 0 for v in group), "10-bit format")
        for i, code in enumerate(group):
            inputs[i//2].append(code >> 6)
    levels = []
    for i, codes in enumerate(inputs):
        scale, measured = row["diagnosticScales"][i], row["signals"][i]
        center = (hi[5] >> (i*16)) & 65535
        require(i == scale["input"] == measured["input"] and scale["columns"] == [i*2, i*2+1] and
                scale["offsetDAC"] == center and 0 < scale["mvPerCode"] < 10 and
                math.isfinite(scale["zeroMV"]), "ADC layout")
        if i == source:
            require(8192 <= hi[22] <= 57344 and (center-hi[22] if up else hi[22]-center) > 500,
                    "offset direction")
        x = [code*scale["mvPerCode"]+scale["zeroMV"] for code in codes]
        count = n//8
        means = [sum(x[:count])/count, sum(x[-count:])/count]
        require(all(near(v, measured[k]) for v, k in zip(means+[min(x), max(x)],
                ("beforeMV", "afterMV", "minMV", "maxMV"))), "sample statistics")
        levels.append(means)
        inputs[i] = x
    x = inputs[source]
    frac = ps / 400
    index = n//2 + int(frac)
    value = x[index] + (x[index+1]-x[index]) * (frac-int(frac))
    # A local average suppresses ADC noise on the slow internal DAC ramp.
    window = slice(n//2-512, n//2+512)
    around = x[window]
    mean = sum(around)/1024
    # Keep both physical storage columns visible. They can differ even
    # when the averaged waveform looks smooth. No lane shift or trim here.
    lanes = [sum(around[k::2])/512 for k in range(2)]
    peer = sum(inputs[1-source][window])/1024
    target, rearm = row["activeMV"], row["rearmMV"]
    require(abs(target-d["levelMV"]) < 2 and (target-rearm if up else rearm-target) > 0, "trip settings")
    before, after = levels[source]
    summary = dict(port=d["module"]["port"], channel=source, rising=up, points=n, ordinal=ordinal,
                   order="".join(map(str, tags)), reads=reads, tdcOffsetPS=ps, tripMV=target,
                   beforeMV=before, afterMV=after, atRefMV=value, nearRefMV=mean, differenceMV=mean-target,
                   laneMeansMV=lanes, peerMeanMV=peer,
                   directionMatches=after > before if up else after < before,
                   spansTrip=min(x) <= target <= max(x))
    return summary, inputs


def load(filename):
    path = Path(filename)
    require(path.stat().st_size <= 1024*1024, "oversized receipt")
    return decode(json.loads(path.read_text(encoding="utf-8")))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--quiet-run", action="store_true", help="require zero hits in every passive arm")
    parser.add_argument("receipts", nargs="+", type=Path)
    args = parser.parse_args()
    results = []
    for path in args.receipts:
        try:
            if args.quiet_run:
                require(path.stat().st_size <= 4*1024*1024, "oversized passive run")
                results.append(quiet(json.loads(path.read_text(encoding="utf-8"))))
            else:
                results.append(load(path)[0])
        except (KeyError, TypeError, ValueError, OverflowError, OSError, IndexError) as exc:
            print(f"{path}: {exc}", file=sys.stderr)
            return 1
    print(json.dumps(results, allow_nan=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
