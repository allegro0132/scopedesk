"""Independent checks of the optional two-input square fixture."""

from io import BytesIO
from random import Random
import unittest

from tools.verify_multi_record import check_tail


class SquareTail(unittest.TestCase):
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
