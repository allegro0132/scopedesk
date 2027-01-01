"""Independent checks of the optional two-input square fixture."""

from io import BytesIO
from random import Random
from struct import pack_into
import unittest

from tools.verify_multi_record import check_edge, check_tail, coordinate


class TriggerPosition(unittest.TestCase):
    def test_reject_foreign_tdc_with_same_phase_and_code(self):
        n = 262144
        for d in (1, 2500):
            dt = 100000*d
            ref, stop = dt+9000, 100000+8201
            header = [0]*32
            header[0], header[15], header[22] = 0x14D524543, ref, stop*64
            header[16:21] = [2 << 61 | 9000, 3 << 61 | ref, 7 << 61 | ref, 0, 4 << 61 | stop]
            timing = dict(referenceTicks=ref, referenceGroup=800000, groupNumerator=0,
                          groupDenominator=200*d, divisor=d, phase=0, minCode=70,
                          maxCode=170, clampedCode=70, rawCode=70)
            record = dict(header=header, timing=timing, triggerSample=n//2)
            for delta in (-20, -19, -18, -1, 0, 128*d-1, 128*d):
                header[19] = 5 << 61 | (ref+delta) << 12 | 70
                if delta in (-19, 0, 128*d-1):
                    self.assertEqual(coordinate(record, n, n//2, d, False), (n//2, 1))
                else:
                    with self.assertRaisesRegex(ValueError, "unrelated TDC"):
                        coordinate(record, n, n//2, d, False)
            header[19] = 0
            timing.update(groupDenominator=d, minCode=0, maxCode=0, clampedCode=0, rawCode=0)
            self.assertEqual(coordinate(record, n, n//2, d, True), (n//2, 1))
            for key in ("rawCode", "clampedCode", "phase"):
                timing[key] = 1
                with self.assertRaisesRegex(ValueError, "unexpected fine code"):
                    coordinate(record, n, n//2, d, True)
                timing[key] = 0


class SquareTail(unittest.TestCase):
    def test_each_last_sample_against_observed_edge(self):
        # The first record is a decoy. At full rate the lanes are AABB,
        # while at divided rates they are ABAB. A phase check must also
        # catch a stale level when the noisy block is not an exact copy.
        n = 1 << 18
        ref = n // 2
        scale = dict(mvPerCode=1, zeroMV=0)
        for divider in (1, 50, 2500):
            period = 2_500_000 // divider
            for rising in (False, True):
                data = bytearray(n * 8)
                for first in [*range(ref - 642, ref + 642, 2), *range(n - 16, n, 2)]:
                    a, b = (300 << 6 if ((i-ref) % period < period//2) == rising else 0
                            for i in (first, first+1))
                    pair = (a, b, -64, -64) if divider == 1 else (a, -64, b, -64)
                    pack_into('<4h', data, 4*(n+first), *pair)
                args = (1, n, ref + .25, divider, scale)
                offset, checked = check_edge(BytesIO(data), *args, rising)
                self.assertAlmostEqual(offset, -.75 * .4 * divider)
                self.assertEqual(checked, 16)
                with self.assertRaisesRegex(ValueError, 'missing or ambiguous'):
                    check_edge(BytesIO(data), *args, not rising)
                for i in range(n-16, n):
                    addr = 4*(n+i-i%2) + (i%2)*(2 if divider == 1 else 4)
                    saved = data[addr:addr+2]
                    pack_into('<h', data, addr, -100 << 6)
                    with self.assertRaisesRegex(ValueError, 'last 16 samples'):
                        check_edge(BytesIO(data), *args, rising)
                    data[addr:addr+2] = saved

    def test_repeat_across_lanes_and_pages(self):
        sample = Random(1583).randbytes(1 << 20)
        for phase in range(8):
            start = len(sample)-64-phase*8
            self.assertEqual(check_tail(BytesIO(sample), 0, 1 << 18, phase), 16 if phase else 8)
            for lag in (64, 1024, 2048):
                damaged = bytearray(sample)
                damaged[start:start+64] = sample[start-lag:start-lag+64]
                with self.assertRaisesRegex(ValueError, f"lag {lag} bytes"):
                    check_tail(BytesIO(damaged), 0, 1 << 18, phase)

    def test_lookback_is_within_the_current_record(self):
        sample = Random(1853).randbytes(1 << 20)
        self.assertEqual(check_tail(BytesIO(sample*2), 1, 1 << 18, 0), 8)
        with self.assertRaisesRegex(ValueError, "truncated"):
            check_tail(BytesIO(sample[:-1]), 0, 1 << 18, 0)
