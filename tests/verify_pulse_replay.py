"""Check the Swift edge tests against the original memory-backed transport.

Supply stdout from SCOPE_TEST_PULSE_DETAILS=1 and seven generated .pxjoint
files. This intentionally accepts only the synthetic paired reader.
"""
from copy import deepcopy
import json
import math
from pathlib import Path
import sys

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools import verify_paired as pair, verify_interleave as ix, verify_pulse_clock as pulse


def check(detail, files):
    rows = [json.loads(line[10:]) for line in detail.read_text().splitlines() if line.startswith("PFI-CHECK ")]
    if len(rows) != 24 or len(files) != 7:
        raise ValueError("Expected all 24 active segments, plus the open group")
    rejected = 0
    peak = 0.
    edges = 0
    independent = []
    for n, path in enumerate(files, 1):
        samples = []
        with path.open("rb") as f:
            doc = pair.header(f.read(pair.HEADER), burst=True)
            f.seek(0)
            info = pair.verify(f, fixture=True, retain=samples)
        assert info["fixture"] and info["jointPass"] == n and len(info["pfi1Gates"]) == 4
        if n == 1:
            assert ix.pilot_fft(doc, info, samples, dict(observations=[])) == dict(openInputs=True, segments=4)
            continue
        timing = list(ix.geometry(doc, info))
        group = rows[4*(n-2):4*(n-1)]
        epoch = timing[0][-1]
        fit = group[1]["alignment"]
        report = dict(alignment=fit, corrections=fit["pairs"], centers=group[1]["centers"])
        train = [ix.weave(samples[k], samples[k+4]) for k in (0, 1)]
        pulse.training(train, timing, report)
        observations = []
        for i, (record, (first, _, delta)) in enumerate(zip(group, timing)):
            assert (record["group"], record["slot"]) == (n, i+1)
            raw = ix.weave(samples[i], samples[i+4])
            original = pulse.read(raw)
            pulse.match(pulse.read(raw, regression=True), record["raw"])
            geometric = ((delta-epoch)*8-first)*800
            observations.append(record["raw"]["relativePS"]-geometric)
            peak = max(peak, abs(original["relativePS"]-record["raw"]["relativePS"]))
            edges += len(original["edges"])
            if i < 2:
                assert "corrected" not in record
                continue
            assert record["alignment"] == fit and record["centers"] == report["centers"]
            lo, filtered = ix.filter_lanes(raw, report, fit["delayPS"]+geometric)
            row = dict(railCounts=[0]*4, pulseBefore=record["raw"], pulseAfter=record["corrected"])
            result = pulse.compare(raw, filtered, row, reference=True, group=first, delta_ticks=delta-epoch)
            assert abs(result["delayFromReferencePS"]-observations[-1]) < .01
            assert abs(result["samplePhaseBeforePS"]-math.remainder(observations[-1], 400)) < .01
            assert abs(result["frequencyHz"]-1000) <= .1 and abs(result["dutyPercent"]-50) < .3
            assert result["windowOriginPS"] == geometric and len(result["plateauSteps"]) == 2
            assert abs(result["delayAfterPS"]) < 10
            assert ix.reconstruction(raw, filtered.astype(np.float32), report,
                dict(appliedDelayPS=fit["delayPS"]+geometric, firstGroup=lo, groups=len(filtered)//2)) < 4e-5
            damaged = deepcopy(record["corrected"])
            for key, dst in [("edges", damaged["edges"][0]), ("pairs", damaged["pairs"][0])]:
                field = "rising" if key == "edges" else "oddOverEven"
                old = dst[field]
                dst[field] = not old if field == "rising" else 1.001*old
                try:
                    pulse.match(record["corrected"], damaged)
                except ValueError:
                    rejected += 1
                else:
                    raise ValueError("Changed diagnostic was accepted")
                dst[field] = old
        ref = dict(hz=1000, epoch=epoch, segmentsPS=observations, delayPS=sum(observations)/4)
        if n <= 4:
            independent.append(ix.pilot_fft(doc, info, samples, dict(observations=[ref]*(n-1))))
            if n == 4:
                reference, start = ref, info["referenceTicks"][0][0]
        else:
            ret = ix.return_phase(doc, info, samples, reference, independent[-1], start)
            assert ret["withinFractionalLimits"]
            assert abs(ret["meanChangePS"]-[3, 7, 4][n-5]) <= 5
        assert math.isfinite(peak) and peak <= 1
        print("Pulse group", n, "delay", round(ref["delayPS"], 3), "ps")
    assert edges == 120 and rejected == 24
    print("120 transitions, 12 complete FIR holdouts and 24 diagnostic corruptions checked")
    print("Maximum difference between Swift and FFT correlation (ps)", peak)


if __name__ == "__main__":
    check(Path(sys.argv[1]), list(map(Path, sys.argv[2:])))
