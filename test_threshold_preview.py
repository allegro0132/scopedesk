"""The preview accepts decimal mV. Comparison rejects type confusion and duplicate keys."""
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase

from tools.check_threshold import check, microvolts, read
from tools.verify_sense import record_selector, relative_selector, settings


class ThresholdPreview(TestCase):
    def test_decimal_voltage(self):
        for text, uv in (("0", 0), ("+.125", 125), ("-0.001", -1), ("002.5", 2500),
                         ("+12500.000", 12500000), ("-12500", -12500000)):
            self.assertEqual(microvolts(text), uv)
        for value in ("", ".", "+", " ++1", "1e2", "1.", "1,000", "2.0000", "000000",
                      "12500.001", "NaN", "-Inf", "−1", "０", "1\n", "3mV", "1\x00", None, True, 100):
            with self.assertRaises(ValueError):
                microvolts(value)

    def test_full_rate_grid(self):
        for span in (50, 1000, 50000):
            inputs = ((span, 20), (span, 20))
            seen = set()
            for side in range(4):
                for step in range(-500, 501):
                    key, source, up, value, width = record_selector(step, inputs, side, 0)
                    self.assertEqual((source, up, value, width), (side & 1, side < 2, span*step//2, 0))
                    self.assertNotIn(key, seen)
                    seen.add(key)
                    if step % 5:
                        self.assertEqual(key >> 14, 2)
                        self.assertEqual(((key >> 12) & 3)*128 + ((key >> 3) & 127), abs(step))
                        with self.assertRaisesRegex(ValueError, "unknown comparator grid"):
                            settings(b"", span, key, version=223, receive=True)
                    else:
                        old = relative_selector((step//5+100)*4+side, inputs, single=False)
                        self.assertEqual(old, (key, source, up, value, width))
            self.assertEqual(len(seen), 4004)

    def test_bad_record_keys(self):
        for magnitude in (*range(0, 501, 5), *range(501, 512)):
            key = ((8+magnitude//128) << 12) | (magnitude%128 << 3)
            with self.assertRaisesRegex(ValueError, "invalid or duplicate record"):
                settings(b"", 1000, key, version=224, receive=True)
        for args in ((-501, 0, 0), (501, 0, 0), (True, 0, 0), (10, 4, 0), (7, 0, 4)):
            with self.assertRaises(ValueError):
                record_selector(args[0], ((50, 20), (1000, 20)), args[1], args[2])

    def test_type_and_identity(self):
        reference = {"version": 223, "step": 1, "activeMV": 2.0, "applied": False}
        check(dict(reference, activeMV=2), reference)
        for patch in ({"activeMV": "2"}, {"activeMV": float("nan")}, {"activeMV": float("inf")},
                      {"applied": 0}, {"step": True}, {"step": 1.0}, {"unknown": 1}, {"version": 222}):
            with self.assertRaises(ValueError):
                check(dict(reference, **patch), reference)
        with self.assertRaises(ValueError):
            check(reference, dict(reference, version=222))

    def test_file_rejections(self):
        with TemporaryDirectory() as tmp:
            p = Path(tmp) / "report.json"
            for blob in ("", "[]", '{"step":1,"step":1}', '{"nested":{"a":1,"a":2}}'):
                p.write_text(blob)
                with self.assertRaises(ValueError):
                    read(p)
            p.write_text('{"step":1}')
            self.assertEqual(read(p), {"step": 1})
            link = Path(tmp) / "link"
            link.symlink_to(p)
            with self.assertRaises(ValueError):
                read(link)

    def test_matching_trigger_and_rearm_codes(self):
        from tools.check_threshold import check_steps, describe_steps
        levels = [
            (-3, -300, -0.30, -1.20, 8, 18, 5),
            (-2, -200, -0.11, -1.10, 9, 19, 5),
            (-1, -100, -0.11, -1.00, 10, 19, 5),
            (0, 0, 0.00, -1.00, 10, 20, 5),
            (1, 100, 0.00, -1.00, 10, 20, 5),
            (2, 200, 0.00, -0.80, 12, 20, 5),
            (3, 300, 0.30, -0.80, 12, 21, 5),
        ]
        chosen = dict(requestedUV=1, nominalUV=0, activeMV=0.0, lowDAC=10, highDAC=20, rising=True)
        info = describe_steps(chosen, levels)
        self.assertEqual((info["validSettings"], info["distinctEdgeCodes"], info["distinctPairs"]), (7, 4, 6))
        self.assertEqual(info["sameEdgeUV"], [0, 100, 200])
        self.assertEqual(info["samePairUV"], [0, 100])
        self.assertEqual((info["lower"]["nominalUV"], info["upper"]["nominalUV"]), (-100, 300))
        check_steps(info, info)
        for replacement in (
            dict(sameEdgeUV=[False, 100, 200]), dict(samePairUV=[0.0, 100]), dict(sameEdgeUV=[0, 200, 100]),
            dict(validSettings=True), dict(lower=None), dict(selected=dict(chosen, rising=1)),
            dict(upper=dict(info["upper"], lowDAC=13)), dict(extra=0),
            dict(upper=dict(info["upper"], activeMV=float("nan"))),
            dict(lower=dict(info["lower"], rearmMV=float("inf"))),
        ):
            with self.assertRaises(ValueError):
                check_steps(dict(info, **replacement), info)
        # With the opposite slope the low DAC supplies the active level.
        reverse = [(s, x, b, a, lo, hi, w) for s, x, a, b, lo, hi, w in levels]
        down = describe_steps(dict(chosen, rising=False, activeMV=-1.0), reverse)
        self.assertEqual(down["sameEdgeUV"], [-100, 0, 100])
        self.assertEqual(down["samePairUV"], [0, 100])
        self.assertEqual((down["lower"]["nominalUV"], down["upper"]["nominalUV"]), (-200, 200))
        for i, missing in [(0, "lower"), (-1, "upper")]:
            _, x, a, _, lo, hi, _ = levels[i]
            endpoint = describe_steps(dict(requestedUV=x, nominalUV=x, activeMV=a,
                                           lowDAC=lo, highDAC=hi, rising=True), levels)
            self.assertNotIn(missing, endpoint)
            with self.assertRaises(ValueError):
                check_steps(dict(endpoint, **{missing: None}), endpoint)
        with self.assertRaises(ValueError):
            describe_steps(dict(chosen, lowDAC=11), levels)
