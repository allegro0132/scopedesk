"""Reconcile simulated receipts without writing any real session evidence."""
import copy
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools import verify_ring as ring


class PairFixture:
    version = 87
    ids = ["0x123", "0x234"]
    bindings = {"A": 42, "B": 43}

    def __init__(self, root):
        self.logs = root / "simulation"
        self.last = {n: dict(DepthClosed=2, PCICommand=0, Recheck=2) for n in "AB"}
        self.status = {"cards": [{"probe": self.last[n]} for n in "AB"]}
        self.states = {}
        self.data = {}

    def read(self, name):
        return self.states[name]

    def log(self, name):
        assert name == "prepared"
        return {"bindings": self.bindings}

    def snapshot(self, phase, aligned):
        assert aligned
        self.states["host-" + phase] = {
            "cards": [{"probe": dict(self.last[n])} for n in "AB"]
        }
        if phase == "live":
            self.states["preflight"] = {"chassis": self.states["host-live"]}

    def populate(self, folder, root):
        status = copy.deepcopy(self.status)
        for number, leaf in enumerate(["depth", "next-3"], 1):
            suffix = "" if number == 1 else "-2"
            directory = root / ("v87-ring" + suffix)
            directory.mkdir()
            (directory / "bindings.json").write_text(json.dumps(list(self.bindings.values())))
            report, extra, stats = ring.inspect(folder / leaf / "A.pxstream", fixture=True)
            assert report["origin"] == "fixture"
            for i, (card, identity) in enumerate(zip("AB", self.ids)):
                def emit(label, obj):
                    (directory / f"{card}-{label}.json").write_text(json.dumps(obj))
                emit("before", status)
                item = dict(report, card=card, registryID=identity)
                self.data[directory / f"{card}.pxstream"] = (item, extra, stats)
                emit("report", item)
                fields = status["cards"][i]["probe"]
                fields.update(extra, RingClosed=number-1)
                emit("after", status)
                fields["RingClosed"] = number
                emit("closed", status)
                self.states[card + "-recheck-both"] = dict(
                    registryID=identity, card=card, configStatus="0x00000020", done=True,
                    pciRestored=True, sequence=3, signature="0x4F68696F", verified=True)

    def run(self, through):
        target = dict(depthBytes=84477952, hostSnapshots=0, independentSnapshots=0)
        with patch.object(ring, "inspect", side_effect=self.data.__getitem__):
            return ring.finish_stream(self, target, self.status, through, source=3)


def reject(pair):
    try:
        copy.deepcopy(pair).run("live")
    except ValueError:
        return
    raise AssertionError("bad transition accepted")


def main(folder):
    with TemporaryDirectory() as scratch:
        root = Path(scratch)
        pair = PairFixture(root)
        pair.populate(folder, root)
        for j, step in enumerate(("a", "stream", "again-a", "again", "live")):
            result = copy.deepcopy(pair).run(step)
            recordings = result["stream"]["cards"]
            assert len(recordings) == min(4, j+1)
            assert all(item["finiteSource"] == 3 for item in recordings.values())
            assert result["independentSnapshots"] == (6 if step == "live" else j+1)
            assert result["hostSnapshots"] == len(recordings)*4
        changed = copy.deepcopy(pair)
        changed.last["B"]["DepthClosed"] = 1
        reject(changed)
        changed = copy.deepcopy(pair)
        changed.data[root / "v87-ring/A.pxstream"][1]["RingSource"] = 2
        reject(changed)
        changed = copy.deepcopy(pair)
        changed.data[root / "v87-ring-2/A.pxstream"][1]["RingPrevious"] = 0
        reject(changed)
        for leaf, route, replacement in [
            ("bindings", [1], 42),
            ("B-report", ["calibrated"], 0),
            ("A-before", ["cards", 1, "probe", "PCICommand"], False),
            ("B-after", ["cards", 1, "probe", "RingClosed"], 1),
            ("A-closed", ["cards", 0, "probe", "RingSource"], 0),
            ("B-closed", ["cards", 0, "probe", "DepthClosed"], 1),
        ]:
            path = root / f"v87-ring/{leaf}.json"
            data = path.read_bytes()
            obj = value = json.loads(data)
            for component in route[:-1]:
                value = value[component]
            value[route[-1]] = replacement
            path.write_text(json.dumps(obj))
            reject(pair)
            path.write_bytes(data)
        (root / "v87-ring-2/B-INCOMPLETE.txt").touch()
        reject(pair)
    print("Two cards: shared slots to two stream rounds, 5 stopping points and 10 malformed receipts checked")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
