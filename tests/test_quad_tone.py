"""Synthetic 5 GS/s tests of the independent raw-column reference fit."""
import itertools
import math
import unittest

from tools.verify_quad_tone import compare


GAIN = [1.02, 1/1.02, 1/1.008, 1.008]
SKEW = [13., -10., 7., -10.]
OFFSET = [2., -2., 1., -1.]
ZERO = -5.


def tone(order, hz=193.7e6, angle=.3, amplitude=216, n=16384, skew=SKEW):
    columns = []
    for k in range(4):
        phase = angle + math.tau*hz*(200*order.index(k)+skew[k])/1e12
        step = math.tau*hz/1.25e9
        level = ZERO+OFFSET[k]
        columns.append([round(level+amplitude*GAIN[k]*math.cos(phase+i*step)) for i in range(n)])
    return columns


class QuadTests(unittest.TestCase):
    def test_permutations(self):
        for i, order in enumerate(itertools.permutations(range(4))):
            hz = (70_025_319., 192_813_049., 288_421_929., 475_331_837.)[i % 4]
            with self.subTest(order=order):
                check = compare(tone(order, hz), tone(order, hz, 1.8), hz+2.1e6, ZERO)
                fit = check['columns']
                self.assertFalse(check['writes_calibration'] or check['absolute_timebase_verified'])
                self.assertEqual(tuple(fit['order']), order)
                self.assertLess(abs(check['fit_hz']-hz), 100)
                for k in range(4):
                    self.assertAlmostEqual(fit['gain'][k], GAIN[k], delta=.0004)
                    self.assertAlmostEqual(fit['offset_code'][k], OFFSET[k], delta=.04)
                    self.assertAlmostEqual(fit['skew_ps'][k], SKEW[k], delta=.35)
                for row in check['validation']:
                    self.assertLess(row['projected_image_dbc'], -67)
                    self.assertLess(row['max_skew_ps'], .8)

    def test_rearm(self):
        order = [3, 0, 1, 2]
        first, second = tone(order), tone(order, angle=.9)
        third, fourth = tone(order, angle=1.1), tone(order, angle=-1.2)
        one = compare(first, second, 193.7e6, ZERO)
        both = compare(first, second, 193.7e6, ZERO, (third, fourth))
        self.assertFalse(one['rearm_checked'])
        self.assertTrue(both['rearm_checked'])
        self.assertEqual(one['columns'], both['columns'])
        self.assertEqual(len(both['validation']), 4)
        for changed in ((third,), (tone(order[::-1]), fourth), (third, tone(order, skew=[0.]*4))):
            with self.assertRaises(ValueError):
                compare(first, second, 193.7e6, ZERO, changed)

    def test_opposite_errors_do_not_cancel(self):
        order = [0, 2, 1, 3]
        good = tone(order)
        early, late = SKEW.copy(), SKEW.copy()
        early[2] -= 9
        late[2] += 9
        a, b = tone(order, skew=early), tone(order, skew=late)
        drift = [x[:8192]+y[8192:] for x, y in zip(a, b)]
        with self.assertRaisesRegex(ValueError, 'local validation'):
            compare(good, drift, 193.7e6, ZERO)
        shifted = [x[:4096]+y[4096:8192]+z[8192:] for x, y, z in zip(a, b, good)]
        with self.assertRaisesRegex(ValueError, 'local validation'):
            compare(shifted, good, 193.7e6, ZERO)
        for gain, offset in ((.012, 0), (0., 2)):
            offset_step = tone(order)
            for i, sample in enumerate(good[1]):
                sign = 1 if i < 8192 else -1
                offset_step[1][i] = round((sample-ZERO)*(1+sign*gain)+ZERO+sign*offset)
            with self.assertRaisesRegex(ValueError, 'local validation'):
                compare(good, good, 193.7e6, ZERO, (good, offset_step))

    def test_rejected(self):
        order = [3, 0, 2, 1]
        good = tone(order)
        bad = tone(order)
        bad[-1][512] = 511
        for row in (tone(order[::-1]), tone(order, amplitude=8), bad, tone(order, 194.2e6),
                    tone(order, skew=[0., 0., 0., 0.]), good[:3], [x[:8000] for x in good]):
            with self.assertRaises(ValueError):
                compare(good, row, 193.7e6, ZERO)
        for freq in (180e6, 0., math.nan):
            with self.assertRaises(ValueError):
                compare(good, good, freq, ZERO)


if __name__ == '__main__':
    unittest.main()
