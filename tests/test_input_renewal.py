"""Offline checks for the order and provenance of local sixteen-record waits."""
from copy import deepcopy
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase

from tools.verify_input import arm_suffix, saved_attempts, check_continuation


class InputRenewal(TestCase):
    def test_evidence(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name in "AB":
                for ordinal in range(1, 5):
                    suffix = arm_suffix(ordinal)
                    ids = [name+'-input'+suffix+'-'+s for s in ('desk', 'cache')]
                    phase = 'input-'+name.lower()+suffix
                    for key in ids+[phase, 'host-'+phase]:
                        path = root / ('v229-'+key+'.json')
                        path.touch()
                    self.assertEqual(saved_attempts(root, 229, name), tuple(range(1, ordinal+1)))
                for key in ('input-', 'host-input-'):
                    p = root / ('v229-'+key+name.lower()+'-2.json')
                    p.unlink()
                    with self.assertRaises(ValueError):
                        saved_attempts(root, 229, name)
                    p.symlink_to('v229-'+key+name.lower()+'.json')
                    with self.assertRaises(ValueError):
                        saved_attempts(root, 229, name)
                    p.unlink()
                    p.touch()
                for wrong in ('-0', '-1', '-01', '-5', '-second'):
                    p = root / ('v229-'+name+'-input'+wrong+'-cache.json')
                    p.touch()
                    with self.assertRaises(ValueError):
                        saved_attempts(root, 229, name)
                    p.unlink()

    def test_settings(self):
        prior = dict(card='A', registryID='0x1', key=201, records=0, tableSHA256='a'*64,
                     fields=dict(InputArm=1, InputCanWait=1, InputRecords=0, InputMaster=0,
                                 InputRestored=1, InputRetained=0, InputTarget=16, InputOrigin=1))
        check_continuation(None, prior, 1, 229)
        for ordinal in (2, 3, 4):
            latest = deepcopy(prior)
            latest['fields'].update(InputArm=ordinal, InputCanWait=int(ordinal<4))
            check_continuation(prior, latest, ordinal, 229)
            for a, b, n, v in [(None, latest, 1, 229), (None, latest, ordinal, 229),
                               (prior, latest, ordinal, 228), (prior, latest, ordinal+1, 229)]:
                with self.assertRaises(ValueError):
                    check_continuation(a, b, n, v)
            for key in ('card', 'registryID', 'key', 'tableSHA256'):
                with self.assertRaises(ValueError):
                    check_continuation(prior, dict(latest, **{key:None}), ordinal, 229)
            for k, value in [('InputCanWait',0), ('InputMaster',1), ('InputRecords',1),
                             ('InputArm',0), ('InputTarget',8), ('InputSeries',1), ('InputCanPair',1),
                             ('InputOrigin',2), ('InputRestored',0), ('InputRetained',1), ('InputHoldoffTicks',1)]:
                row = deepcopy(prior)
                row['fields'][k] = value
                with self.assertRaises(ValueError):
                    check_continuation(row, latest, ordinal, 229)
            prior = latest

    def test_completed_series_depth(self):
        from tools.verify_input import MARKERS, SERIES, target
        checked = 0
        for marker, count in MARKERS.items():
            floor = 168 if count == 2 else 267
            for ver in {167, 168, 228, 229, 266, 267}:
                for offset in range(4):
                    for number in range(1, 5):
                        for closed in (True, False):
                            tag = marker + int(not closed) + (number << 4) + (offset << 8)
                            word = SERIES | (tag << 32) | (0x51600000 + ver - 5)
                            with self.subTest(depth=count, version=ver, arm=number, closed=closed):
                                if ver < floor:
                                    with self.assertRaises(ValueError):
                                        target(word, ver)
                                else:
                                    self.assertEqual(target(word, ver), count)
                                    for corrupted in (word | (1 << 39), word & ~(7 << 36),
                                                      word | (7 << 36), word | (15 << 48)):
                                        with self.assertRaises(ValueError):
                                            target(corrupted, ver)
                                    with self.assertRaises(ValueError):
                                        target(word, ver, False)
                                checked += 1
        self.assertEqual(checked, 960)
