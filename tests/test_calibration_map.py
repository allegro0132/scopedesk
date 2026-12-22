"""Independent checks of the logical 5160 calibration model."""
from collections import Counter
from dataclasses import replace
import json
from pathlib import Path
import unittest

from tools.calibration_map import (
    AC, DC, HIGH_Z, LOGICAL_BYTES, FIELD_TAGS, Entry, Key, layout, verify,
)


class CalibrationMapTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.entries = list(layout())
        cls.by_key = {e.key: e for e in cls.entries}

    def test_digest_and_bounds(self):
        # Recorded once using both NI constructors and the runtime model.
        self.assertEqual(verify(self.entries), {
            "scalars": 3454,
            "sha256": "cf2fa18a7202908cf4f0b1647393a45c3595b51a9da98a7f4d2218db09ed642c",
        })
        self.assertEqual(len(self.by_key), len(self.entries))
        self.assertEqual(Counter(e.key.field for e in self.entries),
                         {11: 810, 12: 810, 13: 810, 130: 330, 131: 330,
                          133: 180, 134: 180, 135: 4})
        end = 0
        for e in self.entries:
            self.assertGreaterEqual(e.offset, end)
            self.assertEqual(e.offset % 4, 0)
            self.assertEqual(e.tag, FIELD_TAGS[e.key.field])
            end = e.offset + 4
            self.assertLessEqual(end, LOGICAL_BYTES)

    def test_model_discriminator(self):
        other = list(layout(False))
        self.assertEqual(verify(other, False)["sha256"],
                         "21634546f32267822404bddac57eaf3d938b905ba582821f88b66f08be51a1b2")
        with self.assertRaises(ValueError):
            verify(other)
        different = [(a, b) for a, b in zip(self.entries, other) if a != b]
        self.assertEqual(len(different), 345)
        for a, b in different:
            self.assertEqual((a.key.mode, a.key.channel, b.key.channel), (4, 1, 2))
            self.assertEqual(replace(a, key=a.key._replace(channel=2)), b)
        for arg in (None, 1, 0, "2CH"):
            with self.assertRaises(ValueError):
                list(layout(arg))

    def test_anchors(self):
        self.assertEqual(self.by_key[Key(130, 0, 0, HIGH_Z, DC, 20, 50)].offset, 740)
        self.assertEqual(self.by_key[Key(131, 1, 4, HIGH_Z, DC, 300, 50000)].offset, 3376)
        self.assertEqual(self.by_key[Key(134, 1, 4, HIGH_Z, DC, 300, 1000)].offset, 4816)
        self.assertEqual(self.by_key[Key(11, 0, 0, 50, AC, 20, 50)].offset, 8288)
        self.assertEqual(self.by_key[Key(12, 1, 4, 50, AC, 500, 5000)].offset, 12092)
        self.assertEqual(self.by_key[Key(13, 1, 4, HIGH_Z, DC, 300, 50000)].offset, 17972)
        self.assertEqual(self.by_key[Key(135, 3)], Entry(Key(135, 3), 18316, 4))
        for bad in (Key(130, 0, 4, 50, DC, 20, 500),
                    Key(133, 0, 4, HIGH_Z, DC, 175, 2000),
                    Key(11, 0, 4, HIGH_Z, AC, 20, 500),
                    Key(11, 0, 4, HIGH_Z, DC, 500, 500),
                    Key(11, 1, 4, 50, AC, 500, 10000),
                    Key(11, 2, 4, 50, AC, 500, 5000)):
            self.assertNotIn(bad, self.by_key)

    def test_axes_are_not_user_settings(self):
        table = Path(__file__).parents[1] / "tests/tomic-frontend.json"
        options = json.loads(table.read_text())["rows"]
        for ohm in (50, HIGH_Z):
            ranges = {round(x[1] * 1000) for x in options if x[0] == ohm}
            points = {k.range_mv for k in self.by_key if k.field == 11 and k.ohm == ohm}
            self.assertNotIn(631, ranges)
            self.assertEqual(points, ranges | {631})

    def test_invalid(self):
        first = self.entries[0]
        for change in (replace(first, offset=first.offset + 1),
                       replace(first, offset=float(first.offset)),
                       replace(first, key=first.key._replace(channel=False)),
                       replace(first, tag=True), replace(first, tag=7), None):
            with self.assertRaises(ValueError):
                verify([change] + self.entries[1:])
        for bad in [self.entries[1:], self.entries + [first],
                    [first, first] + self.entries[2:], self.entries[::-1]]:
            with self.assertRaises(ValueError):
                verify(bad)
