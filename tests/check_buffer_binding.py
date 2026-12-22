"""Recheck the captured v285 pair without access to live PCI devices."""
from copy import deepcopy
import json
import os
from pathlib import Path
import sys
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools import prepare_topaz, verify_buffer


def main(root, version=285):
    assert version in (285, 288)
    root = root.resolve(strict=True)

    def read(label):
        return json.loads((root / (label + ".json")).read_bytes())

    def reject(label, cards, version=version):
        try:
            prepare_topaz.completed_desk(cards, version)
        except ValueError:
            return
        raise AssertionError("not rejected " + label)

    snap = read("buffer-2-B")
    cards = snap["cards"]
    with patch.dict(os.environ, TOPAZ_DESK_ARCHIVE=str(root)):
        prepare_topaz.validate_target(snap, "AB", survey=True, tomic=True)
        reject("earlier stop", read("buffer-2-A")["cards"])
        reject("card order", cards[::-1])
        reject("untyped", cards, float(version))
        changed = deepcopy(cards)
        changed[0]["probe"]["PCICommand"] = False
        reject("boolean as integer", changed)
        summary = read("verified-buffer-2-B")
        for field in ["requestedMHz", "afterRelease", "tableSHA256", "timing", "summary"]:
            altered = deepcopy(summary)
            altered["records"][1][field] = None
            with patch.object(verify_buffer, "audit", return_value=altered):
                reject("changed " + field, cards)
    print("Verified four local records and rejected nine changes of binding or evidence")


if __name__ == "__main__":
    main(Path(sys.argv[1]), *map(int, sys.argv[2:]))
