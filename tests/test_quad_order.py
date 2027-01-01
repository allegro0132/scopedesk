"""The raw-column check must not assume the decoder order."""
import random
import unittest

from tools.verify_quad_order import inspect


def noise(order, seed, memory=0.8):
    rng = random.Random(seed)
    lanes = [[], [], [], []]
    value = 0
    for _ in range(16384):
        for lane in order:
            value = memory*value + rng.gauss(0, 20)
            lanes[lane].append(round((lane+1)*value+lane))
    return lanes


class OrderTests(unittest.TestCase):
    def test_correlated(self):
        for order in ([0, 2, 1, 3], [3, 1, 2, 0], [1, 0, 2, 3]):
            result = inspect([noise(order, 1), noise(order, 2)])
            self.assertEqual(result['candidate'], order)
            self.assertFalse(result['absolute_timebase_verified'] or result['writes_calibration'])

    def test_ambiguous(self):
        self.assertIsNone(inspect([noise(range(4), 1, 0), noise(range(4), 2, 0)])['candidate'])
        a, b = noise(range(4), 1), noise(range(4), 2)
        b[1][:4096], b[2][:4096] = b[2][:4096], b[1][:4096]
        self.assertIsNone(inspect([a, b])['candidate'])
        b[1] = [0]*len(b[1])
        with self.assertRaises(ValueError):
            inspect([a, b])
        a[0].pop()
        with self.assertRaises(ValueError):
            inspect([a, a])
