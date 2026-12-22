"""Offline negative checks for the v285 and v289 stream stop journals."""
import copy
import json
import os
from unittest.mock import patch
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_ram_stop import audit, stopped, session
from tools.prepare_topaz import completed_desk
from tools.verify_desk_setup import identical


def main(root, version=285):
    root = root.resolve(strict=True)
    _, last, stop = session(version)
    result = audit(root, version)
    saved = Path(__file__).resolve().parents[1] / f"docs/v{version}-ram.json"
    if not identical(result, json.loads(saved.read_bytes())):
        raise AssertionError("wrong stop or timings")
    tested = 0
    for prefix in ("", "host-"):
        old = json.loads((root / (prefix + last + "-end.json")).read_bytes())
        current = json.loads((root / (prefix + stop + "-end.json")).read_bytes())
        stopped(old, current, version)
        if not prefix and version == 289:
            with patch.dict(os.environ, TOPAZ_DESK_ARCHIVE=str(root)):
                completed_desk(current["cards"], version)
                for wrong in (old["cards"], current["cards"][::-1], current["cards"][:1]):
                    try:
                        completed_desk(wrong, version)
                    except ValueError:
                        tested += 1
                    else:
                        raise AssertionError("accepted a different final inventory")
        for i, card in enumerate(current["cards"]):
            for key in card["probe"]:
                invalid = copy.deepcopy(current)
                value = card["probe"][key]
                invalid["cards"][i]["probe"][key] = bool(value) if value in (0, 1) else None
                try:
                    stopped(old, invalid, version)
                except ValueError:
                    tested += 1
                else:
                    raise AssertionError("accepted altered field " + key)
    print(len(result["measurements"]), "completed pairs, one protected stop,", tested, "changes rejected")


if __name__ == "__main__":
    main(Path(sys.argv[1]), *map(int, sys.argv[2:]))
