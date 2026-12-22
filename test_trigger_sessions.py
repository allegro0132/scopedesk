"""Dispatch tests only. These empty markers cannot serve as hardware receipts."""
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import TestCase
from unittest.mock import patch

from tools.verify_session import verify


class TriggerSessionSelection(TestCase):
    def test_start_uses_the_correct_audit(self):
        for version, label, audit in (
            (203, "AB-start", "launch"),
            (205, "A-comparator-start", "comparator_start"),
            (212, "AB-gate", "joint_gate"),
            (223, "B-comparator-start-cache", "comparator_start"),
            (223, "desk-joint-gate", "joint_gate"),
        ):
            with self.subTest(label=label), TemporaryDirectory() as tmp:
                root = Path(tmp)
                (root / f"v{version}-{label}.json").touch()
                with patch(f"tools.verify_{audit}.verify_binding", autospec=True) as method:
                    self.assertIs(verify(root, version), method.return_value)
                    method.assert_called_once_with(root, version)

    def test_two_methods_cannot_share_one_binding(self):
        for first, second in (("A-comparator-start", "AB-gate"),
                              ("AB-gate-cache", "AB-start"),
                              ("B-comparator-start", "A-stream-front-desk"),
                              ("desk-joint-gate", "A-input-desk")):
            with self.subTest(first=first, second=second), TemporaryDirectory() as tmp:
                for x in (first, second):
                    (Path(tmp) / f"v223-{x}.json").touch()
                with self.assertRaisesRegex(ValueError, "mixed start"):
                    verify(tmp, 223)

    def test_missing_peer_or_unsupported_version_is_not_a_pass(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "v211-AB-gate.json").touch()
            with self.assertRaisesRegex(ValueError, "shared comparator start version"):
                verify(root, 211)
            (root / "v223-A-comparator-start.json").touch()
            with self.assertRaises((ValueError, FileNotFoundError)):
                verify(root, 223)
            (root / "v222-AB-gate.json").touch()
            (root / "v222-AB-gate-cache.json").symlink_to(root / "missing")
            with self.assertRaisesRegex(ValueError, "linked trigger evidence"):
                verify(root, 222)
