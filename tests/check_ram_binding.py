"""Recheck the captured v286 or v287 pair without access to live PCI devices."""
from copy import deepcopy
import json
import os
from pathlib import Path
import sys
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools import prepare_topaz, verify_ram


def main(root, version=286):
    assert version in (286, 287)
    modes = (["4s-250", "4s-333", "4s-400", "4s-400", "4s-400"] if version == 286 else
             ["4s-200-8m", "4s-400-8m", "4s-500-8m", "4s-500-8m", "4s-500-8m"])
    last = modes[-1]
    root = root.resolve(strict=True)

    def read(label):
        return json.loads((root / (label + ".json")).read_bytes())

    def reject(label, cards, version=version):
        try:
            prepare_topaz.completed_desk(cards, version)
        except ValueError:
            return
        raise AssertionError("not rejected " + label)

    snap = read("5-" + last + "-end")
    cards = snap["cards"]
    with patch.dict(os.environ, TOPAZ_DESK_ARCHIVE=str(root)):
        prepare_topaz.validate_target(snap, "AB", survey=True, tomic=True)
        reject("earlier stop", read("4-" + last + "-end")["cards"])
        reject("card order", cards[::-1])
        reject("untyped", cards, float(version))
        changed = deepcopy(cards)
        changed[0]["probe"]["PCICommand"] = False
        reject("boolean as integer", changed)
        from tools.verify_desk_setup import identical
        proof = verify_ram.audit(root, version, modes, include_timing=True)
        plain = verify_ram.audit(root, version, modes)
        assert identical(plain, read("verified-5-" + last))
        changes = 4
        for i in range(5):
            for j in range(2):
                for prop in ["hostBytesPerSecond", "payloadBytes", "frames", "highWater", "divider", "timing"]:
                    altered = deepcopy(proof)
                    altered["measurements"][i]["cards"][j][prop] = None
                    with patch.object(verify_ram, "audit", side_effect=[altered, plain]):
                        reject("timing " + prop, cards)
                    changes += 1
                altered = deepcopy(plain)
                altered["measurements"][i]["cards"][j]["card"] = str(i)
                with patch.object(verify_ram, "audit", side_effect=[proof, altered]):
                    reject("card identity", cards)
                changes += 1
    print("Verified 5 rounds of RAM acquisitions and rejected", changes, "changes to binding, order, timing or counts")


if __name__ == "__main__":
    main(Path(sys.argv[1]), int(sys.argv[2]) if len(sys.argv) == 3 else 286)
