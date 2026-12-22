import base64
import hashlib
import unittest

from tools.calibration_integrity import AREAS, LOGICAL_BYTES, compare
from tools.calibration_map import layout
from tools.verify_calibration import validate


class IntegrityTests(unittest.TestCase):
    def test_page_zero(self):
        # Calibration starts mid-page on the observed 5160. Page 0 is
        # already selected. Seven subsequent selections and one restore.
        data = bytearray(LOGICAL_BYTES)
        sums = [0] * 6
        for i in (3, 5):
            data[AREAS[i].start] = sums[i] = i
        report = dict(card="A", registryID="0xa", version=90, offset=0x500,
                      failure="none", changes=8, count=len(data), uniform=23,
                      matched=63, pageRestored=True, pciRestored=True, elapsedUS=900,
                      expected=sums, actual=sums, sha256=hashlib.sha256(data).hexdigest(),
                      numeric=base64.b64encode(data).decode())
        for start, changes in ((0x500, 8), (0x1000, 8), (0x1004, 9), (0x9000, 8)):
            r = dict(report, offset=start, changes=changes)
            self.assertEqual(validate(r, "A", "0xa", 90), data)
        for start, changes in ((0x500, 7), (0x500, 9), (0x4fc, 8), (0x504, 8),
                               (0x1001, 9), (0x1004, 8), (0x9004, 9), (True, 8)):
            with self.assertRaises(ValueError):
                validate(dict(report, offset=start, changes=changes), "A", "0xa", 90)

    def setUp(self):
        # Independently known sums for a constant 255 pattern.
        self.raw = bytearray([0xff]) * LOGICAL_BYTES
        for a, n in zip(AREAS, (119, 32, 98, 7428, 82, 20632)):
            self.raw[a.word:a.word + 2] = ((255 * n) % 65536).to_bytes(2, "little")

    @staticmethod
    def different(data):
        return [c.name for c in compare(bytes(data)) if not c.matches]

    def test_coverage(self):
        self.assertEqual(sum(a.fields for a in AREAS), 7115)
        self.assertEqual(sum(a.size for a in AREAS), 28391)
        self.assertEqual([a.word for a in AREAS], [0, 123, 256, 384, 7820, 8036])
        self.assertEqual([a.start for a in AREAS], [4, 128, 260, 388, 7824, 8040])
        self.assertEqual([a.end for a in AREAS], [123, 160, 358, 7816, 7906, 28672])
        for e in layout():
            name = "ExtCal2" if e.key.field in (130, 131, 133, 134) else "SelfCal2"
            self.assertEqual([a.name for a in AREAS if a.start <= e.offset <= a.end - 4], [name])

    def test_each_section(self):
        self.assertFalse(self.different(self.raw))
        for a in AREAS:
            for i in (a.word, a.word + 1, a.start, a.start + a.size // 2, a.end - 1):
                with self.subTest(name=a.name, byte=i):
                    x = self.raw.copy()
                    x[i] ^= 4
                    self.assertEqual(self.different(x), [a.name])

    def test_padding_and_limitations(self):
        in_use = set()
        for a in AREAS:
            in_use.update(range(a.start, a.end))
            in_use.update((a.word, a.word + 1))
        for i in set(range(LOGICAL_BYTES)) - in_use:
            self.raw[i] = 3
        self.assertFalse(self.different(self.raw))
        self.assertTrue(all(c.constant for c in compare(bytes(self.raw))))
        self.assertTrue(all(c.matches and c.constant for c in compare(bytes(LOGICAL_BYTES))))
        # Compensating mutations are invisible to a 16-bit additive sum.
        blank = bytearray(LOGICAL_BYTES)
        blank[4] = 1
        blank[0] = 1
        self.assertFalse(self.different(blank))
        blank[4], blank[5] = 0, 1
        self.assertFalse(self.different(blank))
        self.assertFalse(compare(bytes(blank))[0].constant)

    def test_exact_immutable_input(self):
        for bad in [None, self.raw, b"", bytes(self.raw[1:]), bytes(self.raw) + b"\0"]:
            with self.assertRaises(ValueError):
                compare(bad)


if __name__ == "__main__":
    unittest.main()
