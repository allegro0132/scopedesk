"""The raw-column check must not assume the decoder order."""
import base64
import random
import struct
import unittest

from tools.verify_quad_order import inspect, step_order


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

    def test_step_order_after_each_rearm(self):
        def step(order, ordinal):
            # Generate raw storage words. Quad transfers always carry
            # 131,072 points, independent of their displayed channel.
            a, b = (noise(order, ordinal*2+i) for i in (0, 1))
            columns = [x+y for x, y in zip(a, b)]
            raw = b''.join(struct.pack('<hhhh', *(max(-512, min(511, v)) << 6 for v in group))
                           for group in zip(*columns))
            return dict(ordinal=ordinal, pointsPerInput=131072,
                        diagnosticSamples=base64.b64encode(raw).decode('ascii'))

        order = [3, 1, 2, 0]
        rows = [step(order, i) for i in range(41, 43)]
        report = step_order(rows)
        self.assertEqual(report['candidate'], order)
        self.assertEqual(report['quarter_windows'], 8)
        self.assertEqual(report['rejected_ordinals'], [])
        self.assertFalse(report['absolute_timebase_verified'] or report['writes_calibration'])
        unstable = step_order(rows+[step([0, 2, 1, 3], 43)])
        self.assertIsNone(unstable['candidate'])
        self.assertEqual(unstable['rejected_ordinals'], [43])
        raw = bytearray(base64.b64decode(rows[0]['diagnosticSamples']))
        raw[0] |= 1
        for change in [dict(ordinal=44), dict(pointsPerInput=65536), dict(diagnosticSamples=''),
                       dict(diagnosticSamples=base64.b64encode(raw))]:
            with self.assertRaises(ValueError):
                step_order([rows[0], dict(rows[1], **change)])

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
