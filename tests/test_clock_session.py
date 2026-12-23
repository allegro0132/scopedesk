"""Offline independent clock calibration and negative wire tests."""
from base64 import b64decode, b64encode
from copy import deepcopy
from hashlib import sha256
import json
import math
from pathlib import Path
import struct
import unittest

from tools.verify_clock_session import (AGAIN, PULSE, SPLIT, SWAP, WIRING, bandwidth, counter_history, evidence,
                                        fft_response, plan, receipt, reference_train, setting, wiring)


def table(card, version=294):
    data = bytearray(0x7000)
    data[400] = 42
    struct.pack_into("<II", data, 8120, *((0x5651ff09, 21223) if card == "A" else (0x56534c0c, 21152)))
    sums = [0, 0, 0, 42, 0, sum(data[8040:])]
    return dict(card=card, registryID=hex(10 if card == "A" else 11), version=version,
                offset=0x500, count=0x7000, changes=8, elapsedUS=1010, matched=63,
                uniform=0, failure="none", pageRestored=True, pciRestored=True,
                numeric=b64encode(data).decode(), sha256=sha256(data).hexdigest(),
                expected=sums, actual=sums)


def make_reply(card, number, fs, old, code, tick, version):
    t = table(card, version)
    z, step = (21223, 17324) if card == "A" else (21152, 17217)
    reads, writes, polls, time = (84, 0, 0, 90) if old == code else (89, 5, 2, 572120)
    words = [0x51600000 + version - 5, int(t["registryID"], 16), 0x414c470000000000 + number * (1 << 32) + fs + 200000,
             tick, step << 32 | z, code << 32 | old, writes << 32 | reads, 2 << 32 | polls,
             time, 0x100000001, 0, 0, 0, 0, 0, 0]
    return dict(card=card, registryID=t["registryID"], words=words, reference=tick,
                tableSHA256=t["sha256"], step=number, requestedFS=fs,
                prior=old, code=code, zero=z, stepAS=step, reads=reads, writes=writes,
                readyPolls=polls, elapsedUS=time)


def measure(y):
    return dict(epoch=-737, hz=100000000, delayPS=y, segmentsPS=[y-2, y, y+1, y+1],
                residualPS=(y+200) % 400-200, maxScatterPS=2)


class ClockChecks(unittest.TestCase):
    def test_declared_tip_positions(self):
        for version in [295, 298, 299]:
            for stage, normal in enumerate(WIRING, start=1):
                self.assertEqual(wiring(stage, version, normal, None), normal)
                for label in (SPLIT, SWAP, AGAIN, "other"):
                    for previous in (None, SPLIT, "measure", SWAP):
                        if version >= 299 and ((label == SPLIT and stage in (5, 6)) or
                            (label == SWAP and stage in (6, 7) and previous == SPLIT) or
                            (label == AGAIN and stage > 4)):
                            self.assertEqual(wiring(stage, version, label, previous), label)
                        else:
                            with self.assertRaises(ValueError):
                                wiring(stage, version, label, previous)

    def test_pulse_series(self):
        for n, label in enumerate(PULSE, start=1):
            prior = None if n == 1 else PULSE[n-2]
            self.assertEqual(wiring(n, 304, label, prior), label)
            for version, old in ((303, prior), (304, WIRING[n-1]), (304, SPLIT)):
                with self.assertRaises(ValueError):
                    wiring(n, version, label, old)
            if n > 1:
                if n <= 4:
                    with self.assertRaises(ValueError):
                        wiring(n, 304, WIRING[n-1], prior)
                else:
                    self.assertEqual(wiring(n, 304, "measure", prior), "measure")
                    with self.assertRaises(ValueError):
                        wiring(n, 304, AGAIN, prior)
        series = [dict(measure(y), hz=1000) for y in [1332, 1432, 1600]]
        self.assertEqual(plan(series[:2])[0], 168000)
        self.assertEqual(plan(series)[0], 0)
        for bad in [dict(measure(1432), hz=1001), measure(1432), dict(measure(100232), hz=1000)]:
            with self.assertRaises(ValueError):
                plan([series[0], bad])

    def test_response(self):
        for direction in (1, -1):
            a = measure(1353)
            b = measure(1353+100*direction)
            fs, correction = plan([a, b])
            self.assertEqual(fs, 147000 if direction == 1 else 53000)
            self.assertEqual(correction["sign"], direction)
            self.assertEqual(plan([a, b, measure(b["delayPS"]+fs*direction//1000)])[0], 0)
        a = measure(4940)
        b = measure(-4960)
        self.assertEqual(plan([a, b])[0], 160000)
        self.assertEqual(plan([a, b, measure(-4801)])[0], 0)

    def test_pilot_checkpoints(self):
        words = [0] * 160
        words[13] = 34
        elapsed = 1020
        counts = [0]*3 + [1]*6 + [2]*6 + [3]*6 + [4]
        for i, n in enumerate(counts):
            if i:
                elapsed += 2000 if i in (1, 4, 10, 16) else 30000
            words[56+2*i] = elapsed | ((1024 if n < 4 else 0) << 32)
            words[57+2*i] = 0xc03 << 32 | n << 16 | (10 if n == 4 else 5)
        self.assertEqual(reference_train(words)["completed"], counts)
        self.assertEqual(reference_train(words)["elapsedUS"][-1], elapsed)
        for i in range(22):
            k = 57+2*i
            for bit in [0, 16, 32]:
                bad = words.copy()
                bad[k] ^= 1 << bit
                with self.assertRaises(ValueError):
                    reference_train(bad)
            if i:
                bad = words.copy()
                bad[k-1] -= 1
                with self.assertRaises(ValueError):
                    reference_train(bad)
        words[57+2*18] = words[57+2*21]
        with self.assertRaises(ValueError):
            reference_train(words)

    def test_coarse_reference_history(self):
        samples = [[[100+i*200+j*3+offset for j in range(4)] for offset in (17, 5)]
                   for i in range(7)]
        out = counter_history(samples)
        self.assertEqual(out, dict(events=28, nominalTickPS=6400, spanTicks=[1209, 1209],
                                   initialDifferenceTicks=-12, lastDifferenceTicks=-12,
                                   spreadTicks=0, largestChangeTicks=0))
        samples[2][1][0] += 1
        self.assertEqual(counter_history(samples)["largestChangeTicks"], 1)
        for bad in ([], [samples[0]]*2, [samples[0][1:]], [[samples[1][0][:3], samples[1][1]]]):
            with self.assertRaises(ValueError):
                counter_history(bad)

    def test_independent_phase_response(self):
        self.assertIsNone(fft_response([], [], []))
        for first, second, last in [(1353, 1453, 1601), (1353, 1253, 1199),
                                    (4940, -4960, -4801), (-4940, 4960, 4800), (41, 141, 0),
                                    (100, 200, 400)]:
            obs = [measure(x) for x in (first, second, last)]
            # Preserve the signed midpoint convention of Swift.remainder.
            for m in obs:
                m["residualPS"] = math.remainder(m["delayPS"], 400)
            fs, correction = plan(obs[:2])
            self.assertEqual(plan(obs)[0], 0)
            initial = 21152
            step = 17217
            trial = initial + round(1e8/step)
            final = initial + round((((trial-initial)*step + fs*1000) % 400000000)/step)
            commands = [make_reply("B", 2, 100000, initial, trial, 81, 302),
                        make_reply("B", 3, fs, trial, final, 93, 302)]
            estimates = [dict(m, minCoherence=.9998) for m in obs]
            for n in range(1, 4):
                report = fft_response(obs[:n], estimates[:n], commands[:n])
                self.assertEqual(report["verified"], n == 3)
                self.assertEqual(report["direction"], correction["sign"] if n >= 2 else None)
                self.assertEqual(len(report["steps"]), n-1)
            for cmd, item in zip(commands, report["steps"]):
                self.assertLess(abs(item["codeDeltaPS"]-cmd["requestedFS"]/1e3), .009)
                self.assertLess(abs(item["errorPS"]), 1.1)
            for changed in (dict(measure(last+18), minCoherence=.999),
                            dict(measure(last), minCoherence=.999, segmentsPS=[last-15, last, last, last+15])):
                self.assertFalse(fft_response(obs, estimates[:2]+[changed], commands)["verified"])
            wrong_step = [estimates[0], dict(measure(first+10), minCoherence=.999), estimates[2]]
            self.assertFalse(fft_response(obs, wrong_step, commands)["verified"])
            for bad in (commands[::-1], commands[:1], commands[:1]+[dict(commands[1], card="A")]):
                with self.assertRaises(ValueError):
                    fft_response(obs, estimates, bad)
            with self.assertRaises(ValueError):
                fft_response(obs, estimates[:2]+[dict(estimates[2], minCoherence=.5)], commands)

    def test_unstable(self):
        a = measure(1353)
        b = measure(1453)
        for m in (measure(1340), measure(1353), measure(1490), dict(b, epoch=0),
                  dict(b, hz=99e6), dict(b, maxScatterPS=60), dict(b, residualPS=1),
                  dict(b, segmentsPS=[1453]*3), dict(b, segmentsPS=[1453]*4)):
            with self.assertRaises(ValueError):
                plan([a, m])
        for y in (1370, 1587, 1613, 1520):
            with self.assertRaises(ValueError):
                plan([a, b, measure(y)])

    def test_filters(self):
        for v in (294, 295):
            self.assertEqual(bandwidth(v, [1000, 1000]), 20)
            for pair in ([33768, 1000], [1000, 33768], [1000.0, 1000], [17384]*2, [True]*2, [], None):
                with self.assertRaises(ValueError):
                    bandwidth(v, pair)
        self.assertEqual(bandwidth(295, [33768]*2), 300)
        with self.assertRaises(ValueError):
            bandwidth(294, [33768]*2)

    def test_wire_and_chain(self):
        for version in (294, 295, 302, 303):
            self.check_version(version)

    def check_version(self, version):
        source = dict(a=dict(table=table("A", version)), b=dict(table=table("B", version)))
        observations = [measure(y) for y in (1353, 1453, 1601)]
        old = None
        for n in range(1, 8):
            active = min(n, 4)
            obs = observations[:n-1]
            fs, fit = plan(obs)
            first = n*10**9
            info = dict(referenceTicks=[[first+i for i in range(4)],
                                        [first-737+i for i in range(4)]])
            proof = dict(observations=obs, fileSHA256=("%064d" % n),
                         verifiedAgainstPilot=n >= 4)
            if fit:
                proof.update(correction=fit)
            if old:
                proof["previousSHA256"] = old["fileSHA256"]
            if n > 4:
                proof["receipts"] = deepcopy(old["receipts"])
            else:
                replies = []
                for i, c in enumerate("AB"):
                    before = 0 if n == 1 else old["receipts"][i]["code"]
                    actual = 0 if i == 0 else fs
                    if c == "A":
                        code = 21223
                    else:
                        code = [21152, 21152 + round(1e8/17217),
                                21152 + round((round(1e8/17217)*17217+147e6)/17217),
                                before][n-1]
                    ref = info["referenceTicks"][i][-1]
                    r = make_reply(c, active, actual, before, code, ref, version)
                    self.assertEqual(receipt(r, table(c, version), ref, before, n, actual)["OscCode"], code)
                    for k in range(16):
                        broken = deepcopy(r)
                        broken["words"][k] ^= 1
                        with self.assertRaises(ValueError):
                            receipt(broken, table(c, version), ref, before, n, actual)
                    replies.append(r)
                proof["receipts"] = replies
            fields = evidence(proof, n, source, info, proof["fileSHA256"], old)
            self.assertEqual(fields is None, n > 4)
            for key, value in (("fileSHA256", "0"*64), ("previousSHA256", "e"*64),
                               ("verifiedAgainstPilot", n < 4), ("receipts", proof["receipts"][::-1])):
                with self.assertRaises(ValueError):
                    evidence(dict(proof, **{key:value}), n, source, info, proof["fileSHA256"], old)
            old = proof

    def test_ni_four_stage_codes(self):
        path = Path(__file__).resolve().parents[1] / "docs/phase-clock-ni.json"
        trace = json.loads(path.read_bytes())
        self.assertTrue(trace["emulated"])
        self.assertEqual(trace["hardwareWrites"], 0)
        self.assertFalse(trace["phaseMeasured"] or trace["synchronized"])
        stages = trace["zeroStatus"]
        self.assertEqual(stages["modeledStatus"], 0)
        self.assertEqual(stages["trialFS"], {"A": 0, "B": 100000})
        for card in "AB":
            image = b64decode(table(card)["numeric"])
            rows = stages["byCard"][card]
            self.assertEqual([r["correctionFS"] for r in rows], [0] if card == "A" else
                             [-200000, -150000, -100000, -1, 0, 1, 53000, 147000, 200000])
            for row in rows:
                codes, counts = [], []
                previous = 0
                for fs in (0, stages["trialFS"][card], row["correctionFS"], 0):
                    _, _, code = setting(image, previous, fs)
                    codes.append(code)
                    counts.append(4 if code == previous else 11)
                    previous = code
                self.assertEqual(row["codes"], codes)
                self.assertEqual(row["operations"], counts)

    def test_wrapping(self):
        data = bytearray(0x7000)
        struct.pack_into("<II", data, 8120, 0x56534c0c, 21152)
        self.assertEqual(setting(data, 21152, -100000), (21152, 17217, 21152+round(3e8/17217)))
        for current, amount in [(0, 1), (21151, 0), (0, 200001), (21152, -200001), (65535, 0)]:
            with self.assertRaises(ValueError):
                setting(data, current, amount)
