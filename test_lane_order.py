"""A directional correlation can distinguish a lag. It cannot certify timing."""
from math import sqrt
from random import Random
import struct
import subprocess
from tempfile import TemporaryDirectory
import unittest

from tools.verify_lane_order import BLOCKS, GROUPS, PAIRS, WIDTH, build, correlations, depth, summarize


def pearson(a, b):
    x, y = sum(a) / len(a), sum(b) / len(b)
    numerator = sum((i - x) * (j - y) for i, j in zip(a, b))
    return numerator / sqrt(sum((i - x) ** 2 for i in a) * sum((j - y) ** 2 for j in b))


def encode(columns):
    return b''.join(struct.pack('<hhhh', *(x * 64 for x in row)) for row in zip(*columns))


class LaneOrder(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.workspace = TemporaryDirectory()
        cls.addClassCleanup(cls.workspace.cleanup)
        cls.program = build(cls.workspace.name)

    def test_directions_and_controls(self):
        rng = Random(5160)
        def source():
            x = [rng.randint(-256, 255) for _ in range(WIDTH + 1)]
            return x[:-1], [a + b for a, b in zip(x, x[1:])]
        a, b = source()
        c, d = source()
        # The two ends have opposite order. Neither the middle nor an
        # artificial product from a different window may affect a score.
        middle = bytes([0, 128, 192, 127]) * (2 * (GROUPS - 2 * BLOCKS * WIDTH))
        pieces = [encode([a,b,c,d]) * BLOCKS, middle, encode([b,a,d,c]) * BLOCKS]
        scores = correlations(self.program, b''.join(pieces))
        for pair, (x, y) in zip(PAIRS, [(a,b), (c,d), (a,c), (b,d)]):
            expected = [pearson(x,y), pearson(x[1:],y[:-1]), pearson(x[:-1],y[1:])]
            for triple in scores[pair][:BLOCKS]:
                for actual, value in zip(triple, expected):
                    self.assertAlmostEqual(actual, value, places=11)
            if pair in ('01','23'):
                first = summarize(scores[pair][:BLOCKS])
                last = summarize(scores[pair][BLOCKS:])
                self.assertEqual((first['forward'], last['reverse']), (BLOCKS, BLOCKS))
                self.assertGreater(first['meanDelta'], 0.65)
                self.assertEqual(first['meanDelta'], -last['meanDelta'])
            else:
                self.assertLess(abs(summarize(scores[pair])['meanDelta']), 0.04)

    def test_geometry_by_source_and_extension(self):
        for suffix, permitted, fixture in (
                ('.pxmanual', (2,4,8,16), False), ('.pxreturn', (2,), False),
                ('.pxjoint', (2,4,8,16), False), ('.pxjoint', (2,4,8,16), True),
                ('.pxfast', (2,), False), ('.pxburst', (4,8,16), False),
                ('.pxinput', (1,2,4,8,16), False), ('.pxpassive', (2,), True)):
            for n in range(18):
                size = (65536 + n * 53 * 500864) * (2 if suffix == '.pxjoint' else 1)
                if n in permitted:
                    self.assertEqual(depth(suffix, size, fixture), n)
                else:
                    with self.assertRaises(ValueError):
                        depth(suffix, size, fixture)
                for bad in (size - 1, size + 1):
                    with self.assertRaises(ValueError):
                        depth(suffix, bad, fixture)
                if suffix not in ('.pxjoint', '.pxfast'):
                    with self.assertRaises(ValueError):
                        depth(suffix, size, not fixture)
        with self.assertRaises(ValueError):
            depth('.pxstream', 65536 + 106 * 500864)

    def test_constant_ties_and_no_votes(self):
        x = [-512, 510, 511, -1] * (WIDTH // 4)
        block = encode([x, x, [5] * WIDTH, x])
        samples = (block * (GROUPS // WIDTH + 1))[:8 * GROUPS]
        scores = correlations(self.program, samples)
        self.assertEqual(summarize(scores['01'])['ties'], 2 * BLOCKS)
        missing = summarize(scores['23'])
        self.assertEqual(missing['noVariance'], 2 * BLOCKS)
        self.assertIsNone(missing['meanDelta'])
        self.assertEqual(missing['forward'] + missing['reverse'] + missing['ties'], 0)

    def test_format_checks_also_cover_unused_groups(self):
        with self.assertRaises(ValueError):
            correlations(self.program, b'')
        record = bytearray(GROUPS * 8)
        for pos in [0, len(record)//2, len(record)-2]:
            record[pos] = 1
            with self.assertRaises(subprocess.CalledProcessError) as caught:
                correlations(self.program, record)
            self.assertEqual(caught.exception.returncode, 3)
            record[pos] = 0
        for sample, code in [(record[:-1], 2), (record + b'X', 5)]:
            result = subprocess.run([self.program], input=sample, stdout=subprocess.DEVNULL)
            self.assertEqual(result.returncode, code)
