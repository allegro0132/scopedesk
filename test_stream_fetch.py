"""The NI stream comparison can be tested without NI or any hardware."""
from hashlib import sha256
from itertools import product
import struct
import unittest

from tools.trace_stream_fetch import Recovered, STEP, classify, offsets
from tools.verify_stream_codes import response_block, response_blocks, check_response, ordinary_clock


class Converter:
    def __init__(self, fault=""):
        self.fault = fault

    def convert(self, channels, payload, left):
        if (channels, left) != (2, True):
            raise ValueError("wrong converter format")
        a, b = payload[::2], payload[1::2]
        return {"swap": [b, a], "missing": [a], "reverse": [a, b[::-1]],
                "tail": [a, b[:-1]], "duplicate": [a, a],
                "one": [a, b[:-1] + (b[-1]+1,)]}.get(self.fault, [a, b])


class StreamFetch(unittest.TestCase):
    def test_clock_sweeps(self):
        a = [1]*4+[8]*4+[16]*4+[40]*4
        b = [6]*4+[9]*4+[15]*4
        for shape, version, starts in [(a, 228, (0,4,8,12)), (b, 220, (0,4,8))]:
            self.assertEqual(response_blocks(shape, version), starts)
            for j, d in enumerate(shape):
                self.assertEqual(response_block(d, version, j+1), starts[j//4])
                altered = list(shape)
                altered[j] = 2*d
                with self.assertRaises(ValueError):
                    response_blocks(altered, version)
        self.assertEqual(response_blocks([5]*4, 191), (0,))
        self.assertEqual(response_blocks([16]*4, 227), (0,))
        self.assertEqual(response_block(16, 227, 9), 0)
        for x in (False, True, 1.0, 0, 17, -1, 2**32+1):
            with self.assertRaises(ValueError):
                response_block(1, 228, x)
        for seq in [a, a[:8], b[:4], b[4:8], [2,1,1,1], [], a+[40]]:
            with self.assertRaises(ValueError):
                response_blocks(seq, 227)

    def test_ordinary_clocks_only(self):
        report = dict(probeVersion=228)
        state = dict(RingSource=4)
        self.assertTrue(ordinary_clock(report, state))
        self.assertFalse(ordinary_clock(report, {}))
        self.assertFalse(ordinary_clock(dict(probeVersion=227), state))
        for key in ("pairedArm", "sharedStart"):
            self.assertFalse(ordinary_clock({**report,key:None}, state))
        for key in ("RingFrontStepTag", "RingFrontEdgeTag", "RingFrontGate"):
            self.assertFalse(ordinary_clock(dict(report, front=dict(fields={key:0})), state))

    def test_response_match_is_unique(self):
        four = [dict(card="A",divider=x) for x in (500, 2500, 5000, 12500)]
        for item in four:
            check_response(item, {"A":four})
            for altered in [four+[item], [r for r in four if r != item]]:
                with self.assertRaises(ValueError):
                    check_response(item, {"A":altered})

    def test_assignments(self):
        for mapping in product((0, 1, None), repeat=4):
            candidates = offsets(mapping)
            valid = sorted(i for i in mapping if i is not None) == [0, 0, 1, 1]
            self.assertEqual(len(candidates), 4 if valid else 0)
            for p in candidates:
                self.assertEqual(sorted(p), [0, 1, 2, 3])
                self.assertEqual([mapping[i] for i in p], [0, 1, 0, 1])
            self.assertEqual([0, 1, 2, 3] in candidates, mapping == (0, 1, 0, 1))
        for bad in ([0, 1], [0, 1, False, 1], [0, 2, 1, 0]):
            with self.assertRaises(ValueError):
                offsets(bad)

    def test_disconnected_evidence(self):
        base = [0, 0, 0, 0]
        yes = [base, [-810, 17, -790, 0], [-28, 839, 16, 800], base]
        expected = [-80, 83]
        self.assertEqual(classify(yes, 10, expected), [0, 1, 0, 1])
        self.assertEqual(classify([base, [-800]*4, base, base], 10, expected), [0]*4)
        self.assertEqual(classify([*yes[:3], [31, 0, 0, 0]], 10, expected), [None, 1, 0, 1])
        self.assertEqual(classify([base, [-810, 31, 0, 0], [40, 839, 0, 800], base],
                                  10, expected), [None, None, None, 1])
        for malformed in (yes[:-1], [*yes[:3], base[:-1]]):
            with self.assertRaises(ValueError):
                classify(malformed, 10, expected)
        for bad in ([4, 5], [80, -191], [float("nan"), 38]):
            with self.assertRaises(ValueError):
                classify(yes, 10, bad)

    def test_all_words(self):
        frame = struct.pack("<4h", -32768, -64, 0, 32704) * (STEP//8)
        r = Recovered(Converter())
        for _ in range(2):
            r.take(frame)
        groups = STEP // 4
        lanes = [dict(column=i, minCode=q, maxCode=q, sum=q*groups, sumOfSquares=q*q*groups,
                      atMinRail=groups if q == -512 else 0, atMaxRail=groups if q == 511 else 0,
                      mean=float(q), acRMS=0.0, rms=float(abs(q)))
                 for i, q in enumerate((-512, -1, 0, 511))]
        hashes, totals = r.close(dict(groups=groups, lanes=lanes))
        self.assertEqual(hashes, [sha256(struct.pack("<2h", a, b)*groups).hexdigest()
                                  for a, b in [(-32768, 0), (-64, 32704)]])
        self.assertEqual(totals, [-512*groups, -groups, 0, 511*groups])
        with self.assertRaises(ValueError):
            r.close(dict(groups=groups+1, lanes=lanes))
        lanes[3]["sum"] -= 1
        with self.assertRaises(ValueError):
            r.close(dict(groups=groups, lanes=lanes))
        for fault in ("swap", "missing", "reverse", "tail", "duplicate", "one"):
            with self.assertRaises(ValueError):
                Recovered(Converter(fault)).take(frame)
        with self.assertRaises(ValueError):
            r.take(frame[:-8])


if __name__ == "__main__":
    unittest.main()
