"""Offline checks of the two enumerators and the ScopeDesk v280 cold connection."""

import json
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest.mock import patch

from tools.verify_desk_discovery import FILES, HOST_RECEIPTS, PCI_RECEIPTS, identical, snapshot
from tools.verify_desk_setup import DeskEvidence


DOCS = Path(__file__).resolve().parents[1] / "docs"
SAMPLE = DOCS / "v280-discovery"


class DeskDiscovery(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name).resolve()
        for name in FILES:
            shutil.copyfile(SAMPLE / name, self.folder / name)

    def reject(self, names, path, value):
        """Mutate all copies together as well as each boundary separately."""
        original = {}
        for name in names:
            file = self.folder / (name + ".json")
            original[file] = file.read_bytes()
            document = obj = json.loads(original[file])
            for key in path[:-1]:
                obj = obj[key]
            if value is None:
                del obj[path[-1]]
            else:
                obj[path[-1]] = value
            file.write_text(json.dumps(document))
        with self.subTest(receipts=names, path=path, value=value):
            with self.assertRaises((ValueError, KeyError)):
                snapshot(self.folder)
        for file, data in original.items():
            file.write_bytes(data)

    def test_replay_without_host(self):
        with patch("subprocess.run", side_effect=AssertionError("unexpected live command")), \
             patch("subprocess.check_output", side_effect=AssertionError("unexpected live query")):
            expected = json.loads((DOCS / "v280-desk-discovery.json").read_bytes())
            self.assertTrue(identical(snapshot(SAMPLE), expected))
            self.assertTrue(identical(snapshot(self.folder), expected))
            self.assertEqual([row["bdf"] for row in expected["digitizers"]], ["7:0:0", "6:0:0"])
            with self.assertRaises(ValueError):
                snapshot(self.folder, 280.0)

    def test_recorded_idle_scans(self):
        # These are measurements of the standalone model, separate from
        # the native host receipt. Timing is descriptive, never a pass limit.
        report = json.loads((DOCS / "v280-desk-idle.json").read_bytes())
        runs = report["runs"]
        self.assertEqual(len(runs), 3)
        for row in runs:
            with self.subTest(first=row["initialNS"]):
                self.assertTrue(identical(row["afterInitial"], dict(inventory=3, stamp=3, signature=1, link=1, build=1)))
                self.assertTrue(identical(row["afterIdle"], dict(inventory=8, stamp=8, signature=1, link=1, build=1)))
                self.assertTrue(identical(row["afterRescan"], dict(inventory=11, stamp=11, signature=2, link=2, build=2)))
                self.assertTrue(identical([row[k] for k in ("driver", "transport", "state", "selectedInput",
                                                           "intervalSeconds", "simulatedServiceRemovalRejected")],
                                          [280, "standalone", "cold", "B1", 4, True]))
                times = row["idleNS"]
                self.assertEqual(len(times), 5)
                self.assertTrue(all(type(t) is int and t > 0 for t in times + [row["initialNS"], row["rescanNS"]]))
                self.assertTrue(identical(row["idleMedianNS"], sorted(times)[2]))
        self.assertTrue(identical(report["medianNS"], {
            "initial": sorted(row["initialNS"] for row in runs)[1],
            "idle": sorted(t for row in runs for t in row["idleNS"])[7],
            "rescan": sorted(row["rescanNS"] for row in runs)[1],
        }))

    def test_no_aliasing_at_setup_boundary(self):
        # The in-process host, host rescan and independent PCI report have three different files.
        (self.folder / "prepare").mkdir()
        for name in ("prepared", "independently-prepared", "host-independently-prepared"):
            (self.folder / (name + ".json")).write_text(json.dumps(name))
        pair = DeskEvidence(self.folder, 280)
        pair.inventory()
        self.assertEqual(pair.read("prepared"), "independently-prepared")
        self.assertEqual(pair.read("host-prepared"), "host-independently-prepared")
        self.assertEqual(super(DeskEvidence, pair).read("prepared"), "prepared")

    def test_unauthorized_and_consumed(self):
        for n in "AB":
            for key, value in (("authorized", 1), ("consumed", True), ("registryID", "0x0")):
                self.reject([n + "-signed-query"], [key], value)
            log = self.folder / (n + "-denied.log")
            denied = log.read_bytes()
            log.write_text("Unprivileged open 0x00000000\n")
            with self.assertRaises(ValueError):
                snapshot(self.folder)
            log.write_bytes(denied)
        for key, value in (("consumed", [False, 0]), ("services", [1, 2]), ("version", 279)):
            self.reject(["link-window", "link-cold"], [key], value)
        self.reject(["link-window"], ["consumed", 1], True)

    def test_opening_boundaries(self):
        for name in HOST_RECEIPTS:
            self.reject([name], ["cards", 1, "serviceID"], 77)
        for name in PCI_RECEIPTS:
            self.reject([name], ["cards", 0, "registry_id"], "0x2")
        for path, value in [
            (["channelPorts", "A0"], 3), (["controllers", 0, "port"], 2),
            (["controllers", 0, "bdf"], "7:0:0"), (["cards", 1, "probe", "PCICommand"], 4),
            (["cards", 0, "registryID"], 4294971466.0), (["cards", 1, "channels"], 4),
            (["cards", 0, "probe", "ConfigStatus"], 32), (["fpgaByCard", "A", "rechecks"], 1),
            (["transportByCard", "B", "dmaChannels"], 2), (["otherTunnelFunctions"], 1)
        ]:
            self.reject(HOST_RECEIPTS, path, value)
        for path, value in [
            (["channel_map", "B1", "channel"], 0), (["channel_map", "A0", "channel"], False),
            (["cards", 1, "bdf"], "7:0:0"), (["cards", 0, "transport", "configuredPayloadBytes"], 64),
            (["cards", 0, "transport", "configured_payload_bytes"], 64),
            (["cards", 1, "pxie5160_channels"], 4), (["cards", 0, "via_8379"], False)
        ]:
            self.reject(PCI_RECEIPTS, path, value)

    def test_signed_native_status(self):
        for path, value in [
            (["applicationVersion"], 279), (["installedHost"], 1), (["ready"], False),
            (["transport"], "external"), (["tables"], 2), (["edgeWindows"], False),
            (["endpoints", 0, "port"], 3), (["endpoints", 1, "version"], 281),
            (["endpoints", 1, "registryID"], "0x10000104a"), (["endpoints", 1], None),
        ]:
            self.reject(["desk-check"], path, value)

    def test_distinct_native_controls(self):
        for key, value in (("direct", None), ("auto", True), ("offline", 1), ("library", 0),
                           ("smb", 1), ("trigger", 3), ("desk.jack.3.CH1", None),
                           ("desk.jack.2.CH0", 2), ("desk.jack.3.CH3", 1), ("desk.jack.2.TRIG", 0)):
            self.reject(["window"], ["controls", key], value)
        for key, value in (("bundle", "com.example"), ("view", "Other"), ("build", 279)):
            self.reject(["window"], [key], value)

    def test_missing_or_redirected(self):
        file = self.folder / "window.json"
        file.unlink()
        with self.assertRaises(FileNotFoundError):
            snapshot(self.folder)
        file.symlink_to(SAMPLE / file.name)
        with self.assertRaises(ValueError):
            snapshot(self.folder)


if __name__ == "__main__":
    unittest.main()
