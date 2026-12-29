#!/usr/bin/env python3
"""Swift synthetic fixtures plus independent negative controls."""
import copy
import math
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]/"tools"))
import verify_adc_balance as adc


def main(folder):
    t = adc.read(folder/"tone.bin.json")
    m = adc.read(folder/"map.bin.json")
    result = adc.check_pair(t, m)
    assert result["consistent"] and not result["calibrationVerified"] and not result["trimsApplied"]
    assert [p["secondCoreSampleStep"] for p in result["pairs"]] == [1, -1]
    assert [p["dmaPositions"] for p in result["pairs"]] == [[1, 0], [2, 3]]
    assert [p["fifoPositions"] for p in result["pairs"]] == [[2, 1], [3, 0]]
    for p in result["pairs"]:
        assert abs(p["frequencyMHz"]-193.7) <= .05 and abs(p["holdoutFrequencyMHz"]-193.7) <= .05
        assert abs(p["phaseResidualPS"]) < 1 and abs(p["holdoutPhaseResidualPS"]) < 1
        assert abs(p["ratio"]-1) < .002 and abs(p["holdoutRatio"]-1) < .002

    count = 0

    def reject(tone=t, mapping=m):
        nonlocal count
        try:
            adc.check_pair(tone, mapping)
        except ValueError:
            count += 1
            return
        raise AssertionError("inconsistent evidence accepted")

    for field, bad in (("round", True), ("tableSHA256", "0"*64),
                       ("elapsedUS", t["elapsedUS"]+1), ("afterOrdinal", 14),
                       ("trimsApplied", True), ("allSlotsCandidate", False)):
        reject(dict(t, **{field: bad}))
    reject(dict(t, id=dict(t["id"], serviceID=345)))
    for k in range(16):
        q = copy.deepcopy(t)
        q["words"][k] = 2**64-1
        reject(q)
    for i in range(8):
        for key in ("atUS", "done", "writes", "armed", "raw"):
            q = copy.deepcopy(t)
            if key == "raw":
                q["frames"][i]["raw"][4+i] ^= 0x80
            else:
                q["frames"][i][key] = 0xffffffff
            reject(q)
    for k, bad in (("peakMHz", 189), ("controlRMS", .02), ("candidate", 1),
                   ("selectedRMS", 77), ("clipped", True), ("peaks", [300]*4),
                   ("explained", [1]*4), ("recoveredDC", math.nan)):
        q = copy.deepcopy(t)
        q["slots"][0][k] = bad
        reject(q)
    for i in range(16):
        q = copy.deepcopy(m)
        u = q["measurements"][i]
        good = u["reference"]
        u["reference"] = m["measurements"][max(0, i-1)]["reference"] if i else 0
        reject(mapping=q)
        u["reference"] = good
        for k in range(32):
            w = u["receipt"]["words"]
            old = w[k]
            w[k] = 2**64-1
            reject(mapping=q)
            w[k] = old
        for key, bad in (("rails", 12), ("rms", 17), ("mean", .001)):
            item = u["dma"][i % 4]
            old, item[key] = item[key], bad
            reject(mapping=q)
            item[key] = old
    q = copy.deepcopy(m)
    q["measurements"][10]["reference"] = 1
    reject(mapping=q)
    for key, bad in (("span", -32), ("position", 3), ("drift", 1), ("leak", 4)):
        q = copy.deepcopy(m)
        q["positions"][0]["dma"][key] = bad
        reject(mapping=q)
    # Crosstalk on a different lane, or opposite polarity in both of
    # the measured steps. A stale positive result must not survive.
    for lane in (0, 1):
        q = copy.deepcopy(m)
        a, b = q["measurements"][1:3]
        zero = q["measurements"][0]["dma"][lane]["mean"]
        a["dma"][lane]["mean"], b["dma"][lane]["mean"] = zero-16, zero+16
        reject(mapping=q)
        if lane:
            q["positions"][0]["dma"]["span"] = -32
        else:
            del q["positions"][0]["dma"]
        q["identified"] = False
        r = adc.check_pair(t, q)
        assert not r["identified"] and not r["pairs"] and not r["consistent"]

    # Valid receipt with no source. The negative screen still yields a
    # map and never divides by zero or invents a relative phase.
    flat = copy.deepcopy(t)
    flat["allSlotsCandidate"] = False
    for frame in flat["frames"]:
        frame["raw"] = [0]*96
    for s in flat["slots"]:
        s.update(peakMHz=140, explained=[0]*4, peaks=[0]*4, candidate=False,
                 priorDC=0, recoveredDC=0, controlRMS=0, selectedRMS=0)
    screen = adc.check_pair(flat, m)
    assert screen["identified"] and not screen["toneCandidate"] and not screen["pairs"]
    rows, _ = adc.tone(t)
    ps = m["positions"]
    for gain, delay in ((.987, -13), (1.016, 17), (1, 0)):
        a = []
        for j, index in enumerate((2, 1)):
            a.append([])
            for i in range(4):
                phi = i*1.8 + j*(400+delay)*math.tau*193.7e-6
                a[j].append(adc.center([(gain if j else 1)*240*math.sin(phase*math.tau*193.7/1250+phi)
                                       for phase in range(24)]))
            rows[index] = a[j]
        pair = adc.pair_check(rows, ps, 0)
        assert pair["consistent"] and abs(pair["ratio"]-gain) < 1e-6
        assert abs(pair["phaseResidualPS"]-delay) < 1e-4 and abs(pair["holdoutPhaseResidualPS"]-delay) < 1e-4
    # Independent holdout shot changes while training and positions stay fixed.
    for scale in (-1, 1.08):
        q = copy.deepcopy(rows)
        q[1][3] = [scale*x for x in q[1][3]]
        pair = adc.pair_check(q, ps, 0)
        assert not pair["consistent"] and pair["secondCoreSampleStep"] is None
    print(f"FIFO and DMA core fit: two sample orders, three known gain/skew pairs, "
          f"two changed holdouts, two unavailable maps and {count} damaged receipts rejected")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
