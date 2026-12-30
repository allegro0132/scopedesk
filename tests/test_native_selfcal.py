"""Independent disconnected calibration replay with no device access."""

from copy import deepcopy
import json
import math
import unittest

from tools.verify_native_selfcal import compute, decode, from_cache, lane_summary, training, verify


def example(band=20, full=True):
    ident = dict(registryID=123, serviceID=456, switchID=789, port=2, controller=100, bdf="7:0:0")
    meta = dict(id=ident, tableSHA256="a"*64, boot="fixture")
    steps = [1, 5, 3, 5, 3, 1, 3, 1, 5, 3, 1, 4, 2, 5, 5, 2, 3, 4, 1, 4, 1, 5, 3, 2]
    rows, edges = [], []
    ordinal = 34

    def header():
        nonlocal ordinal
        ordinal += 1
        return dict(ordinal=ordinal, reference=1234567*ordinal, **({} if band == 20 else {"bandMHz": band}))

    for i, slot in enumerate(steps):
        mv = (slot-3)*62.5
        for ch in range(2):
            delta = (.012*mv+1) if ch == 0 else 0.0
            rows.append(dict(**header(), slot=slot, rising=i % 2 == 0, input=ch, modelMV=mv,
                             evenMV=mv-delta/2, oddMV=mv+delta/2, noiseMV=1.2, driftMV=0.1))
    if full:
        for i, bias in enumerate([0, 10, -10, -20]):
            source = dict(input=i//2, rising=i % 2 == 0)
            offset = round(-bias/2.5)
            alternative = offset-1
            # CH 1 rising selects the adjacent code after the first scan.
            fit = [-16, 0, 16, 0, 16, -16, 16, -16, 0]
            test = [-16, -8, 0, 8, 16, 16, 8, 0, -8, -16, 0, 16, -8, 8, -16]
            commands = [(k, bias) for k in fit]
            for change in [offset, alternative, alternative if i == 2 else offset]:
                commands += [(k+change, bias+(2 if i == 2 else 0)) for k in test]
            points = []
            for step, error in commands:
                mean = step*2.5+error
                dx = 15 if source["rising"] else -15
                points.append(dict(**header(), source=source.copy(), steps=step, tableMV=step*2.5,
                                   evenMV=mean, oddMV=mean, beforeMV=mean-dx, afterMV=mean+dx, peerMV=0.0))
            edges.append(dict(**meta, points=points, source=source))
    return dict(adc=dict(**meta, readings=rows), edges=edges)


def sensor(ordinal, sequence, code=1):
    start = 0x80000000 if code == 2 else 0
    reply = {1: 37, 2: 0, 3: 26, 4: 0, 5: 149}[code]
    last = reply if code != 3 else 42
    writes, valid = int(code != 2), int(code == 1)
    return [0x51600130, 123, 0x54454d5000000000 | sequence, code << 32,
            (reply << 32) | start, ((last*valid) << 32) | last, (writes << 32) | 1,
            (writes << 32) | (85+2*writes), 60, 0x100000001, (valid << 32) | 1,
            (ordinal << 32) | 0x544d5031]


class NativeSelfCal(unittest.TestCase):
    def test_internal_walk_is_bounded_and_local(self):
        from tools.verify_native_selfcal import sample, walk_mv
        source = dict(input=1, rising=False)
        # The wide average sits above the nominal threshold. A separate
        # excursion witnessed by both ADC columns explains the crossing.
        q = dict(source=source, steps=0, tableMV=0., beforeMV=65., afterMV=-14., peerMV=0.,
                 evenMV=35., oddMV=35., bandMHz=300,
                 internalSample=dict(evenMV=-13., oddMV=-13., leadPS=61400,
                                     peakMV=47., slewMVPerNS=-20., peakLeadPS=60500))
        pos, bias = sample(q, 0, source)
        self.assertAlmostEqual(pos, -10.2)
        self.assertEqual(pos, bias)
        for s in range(-40, 41):
            self.assertLessEqual(abs(walk_mv(s)), min(4., abs(s)*.4))
        for key, value in [("slewMVPerNS", None), ("slewMVPerNS", 40.01), ("slewMVPerNS", True),
                           ("slewMVPerNS", float("nan")), ("leadPS", 64400), ("peakLeadPS", 62300), ("peakMV", 40.),
                           ("oddMV", -7.), ("missing", None)]:
            broken = deepcopy(q)
            if key == "missing":
                del broken["internalSample"]["slewMVPerNS"]
            else:
                broken["internalSample"][key] = value
            self.assertRaises(ValueError, sample, broken, 0, source)
        self.assertRaises(ValueError, sample, dict(q, bandMHz=175), 0, source)
        self.assertRaises(ValueError, sample, dict(q, evenMV=49., oddMV=49.), 0, source)
        del q["internalSample"]
        self.assertRaises(ValueError, sample, q, 0, source)

    def test_training_limits(self):
        for b in (20, 175, 300):
            edge = example(b)["edges"][1]
            for bias in (10.0, 22.5, 23.0):
                rows = deepcopy(edge["points"][:9])
                for row in rows:
                    for key in ("evenMV", "oddMV", "beforeMV", "afterMV"):
                        row[key] += bias-10
                ok = bias <= 22.5
                fit = dict(residualsMV=[bias]*9, levelMediansMV=[bias]*3, medianMV=bias,
                           maximumDeviationMV=0., maximumLevelDeviationMV=0., withinBiasLimit=ok,
                           withinSpreadLimit=True, withinLevelLimit=True, passed=ok)
                doc = dict(module=edge["id"], points=rows, fit=fit, verifiedUnmap=True, savedCorrection=False)
                check = training(doc)
                self.assertEqual(check["fit"]["passed"], ok)
                self.assertEqual(check["bandwidthMHz"], b)
                self.assertRaises(ValueError, training, dict(doc, timing={}))
                self.assertRaises(ValueError, training, dict(doc, points=[dict(rows[0], internalSample={})]+rows[1:]))
                self.assertRaises(ValueError, training, dict(doc, savedCorrection=True))
                self.assertRaises(ValueError, training, dict(doc, fit=dict(fit, passed=not ok)))
                self.assertRaises(ValueError, training, dict(doc, points=rows[::-1]))
                self.assertRaises(ValueError, training, dict(doc, points=rows[:-1]))
                rows[-1]["bandMHz"] = 175 if b != 175 else 300
                self.assertRaises(ValueError, training, doc)

    def test_expected_and_cache(self):
        cache = {}
        for band in (20, 175, 300):
            for full in (False, True):
                d = example(band, full)
                r = compute(d, band, full)
                out = verify(d, r)
                first, second = out["lanes"]
                self.assertAlmostEqual(first["ratio"], 1.006/.994)
                self.assertAlmostEqual(first["offsetMV"], 1)
                self.assertLess(first["afterMV"], .00001)
                self.assertTrue(first["eligibleForDC"])
                self.assertFalse(second["eligibleForDC"])
                self.assertEqual(out["frames"], 264 if full else 48)
                if full:
                    self.assertEqual([e["deltaSteps"] for e in r["comparators"]], [0, -4, 4, 8])
                    self.assertEqual(r["comparators"][2]["nodeSteps"], [3]*5)
                    self.assertEqual(out["edges"][2]["maximumMedianErrorMV"], .5)
                if band == 20:
                    del r["adc"]["bandwidthMHz"]
                    self.assertEqual(verify(d, r), out)
                key = "ScopeDesk.SelfCal.v1.2." + ("full" if full else "dc")
                key += "" if band == 20 else f".MHz{band}"
                self.assertRaises(ValueError, from_cache, cache, r)
                cache[key] = json.dumps(d).encode()
                self.assertEqual(verify(from_cache(cache, r), r), out)
                self.assertRaises(ValueError, verify, example(175 if band == 20 else 20, full), r)

    def test_reject_corruption(self):
        d = example(300)
        r = compute(d, 300, True)
        for idx in range(264):
            c = deepcopy(d)
            row = c["adc"]["readings"][idx] if idx < 48 else c["edges"][(idx-48)//54]["points"][(idx-48)%54]
            del row["bandMHz"]
            self.assertRaises(ValueError, verify, c, r)
        for name, change in [
            ("input", 1), ("slot", 5), ("noiseMV", .07), ("driftMV", 9), ("oddMV", 100),
            ("ordinal", 2), ("rising", 1), ("reference", 0), ("evenMV", math.inf), ("modelMV", -125.01)
        ]:
            c = deepcopy(d)
            c["adc"]["readings"][0][name] = change
            self.assertRaises(ValueError, verify, c, r)
        for name, change in [
            ("source", dict(input=1, rising=False)), ("steps", 5), ("tableMV", 0), ("beforeMV", 0),
            ("peerMV", -15), ("ordinal", 1), ("reference", 1), ("oddMV", math.nan), ("evenMV", 0)
        ]:
            c = deepcopy(d)
            c["edges"][0]["points"][0][name] = change
            self.assertRaises(ValueError, verify, c, r)
        for name, change in [("boot", "reboot"), ("tableSHA256", "0"*64),
                             ("id", dict(d["adc"]["id"], serviceID=7890))]:
            c = deepcopy(d)
            c["edges"][3][name] = change
            self.assertRaises(ValueError, verify, c, r)
        for key in ("through", "bandwidthMHz", "writesToEEPROM", "appliedToModule", "verifiedUnmap",
                    "externalAccuracyVerified", "inputOhms", "frontMVpp"):
            self.assertRaises(ValueError, verify, d, dict(r, **{key: 1}))
        for k in ("biasMV", "nodeSteps", "maximumMedianErrorMV", "bandMHz", "nodeBiasMV"):
            c = deepcopy(r)
            c["comparators"][1][k] = 999
            self.assertRaises(ValueError, verify, d, c)
        for k in ("beforeMV", "afterMV", "offsetMV", "ratio", "maximumCommonErrorMV", "evenSlope"):
            c = deepcopy(r)
            c["adc"]["fits"][0][k] = 100
            self.assertRaises(ValueError, verify, d, c)
        self.assertRaises(ValueError, decode, b'{"id":1,"id":1}')

    def test_sensor_and_quality_gate(self):
        d = example(20, False)
        for code in range(1, 6):
            part = d["temperature"] = dict(start=sensor(34, 7, code), end=sensor(82, 8, code))
            r = compute(d, 20, False)
            self.assertEqual(r["temperature"]["start"].get("celsius"), 37 if code == 1 else None)
            self.assertEqual(verify(d, r)["frames"], 48)
            for i in (0, 1, 2, 3, 6, 7, 9, 10, 11):
                part["end"][i] ^= 1
                self.assertRaises(ValueError, verify, d, r)
                part["end"][i] ^= 1
        for before, after, ok in [(.1, .061, False), (.6, .52, False), (1, .65, False),
                                  (1, .649, True), (.34, .37, False)]:
            summary = lane_summary(dict(input=0, ratio=1, offsetMV=0, beforeMV=before, afterMV=after))
            self.assertEqual(summary["eligibleForDC"], ok)


if __name__ == "__main__":
    unittest.main()
