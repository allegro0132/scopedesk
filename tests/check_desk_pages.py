"""Replay v276 build authorization and rejection checks. No device operations."""
from copy import deepcopy
import json
import os
from pathlib import Path
import sys
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from tools import verify_desk_pages as pages, prepare_topaz


def main(root):
    root = Path(root).resolve(strict=True)
    def load(name):
        return json.loads((root / (name + ".json")).read_bytes())

    cards = load("joint-2")["cards"]
    count = 0
    def reject(label, fn, *args):
        nonlocal count
        try:
            fn(*args)
        except ValueError:
            count += 1
        else:
            raise AssertionError("accepted " + label)

    with patch.dict(os.environ, TOPAZ_DESK_ARCHIVE=str(root)):
        # Verify the preceding group in full, including all raw waveforms.
        prepare_topaz.completed_desk(cards, 276)
        reject("version as a float", prepare_topaz.completed_desk, cards, 276.0)
        reject("swapped cards", prepare_topaz.completed_desk, cards[::-1], 276)
        reject("earlier binding", prepare_topaz.completed_desk, load("joint-1")["cards"], 276)
        for board in (0,1):
            wrong = deepcopy(cards)
            wrong[board]["probe"]["JointRetained"] = False
            reject("typed as boolean", prepare_topaz.completed_desk, wrong, 276)
        # Only for the mutation matrix, avoid rescanning the unchanged
        # ~200 MiB predecessor. Preserve the real metadata and both readers.
        read = pages.DeskEvidence.read
        baseline = load("verified-series-1")
        with patch.object(pages, "verify", side_effect=lambda *a, **kw: deepcopy(baseline)):
            prepare_topaz.completed_desk(cards, 276)
            def attempt(key, fields, bad):
                def changed(self, name):
                    value = read(self, name)
                    if name == key:
                        node = value
                        for field in fields[:-1]:
                            node = node[field]
                        if bad is None:
                            del node[fields[-1]]
                        else:
                            node[fields[-1]] = bad
                    return value
                with patch.object(pages.DeskEvidence, "read", changed):
                    reject(key+" "+str(fields), prepare_topaz.completed_desk, cards, 276)
            for key in ("joint-2","host-joint-2"):
                for i, card in enumerate(load(key)["cards"]):
                    for k, value in card["probe"].items():
                        if k.startswith("Joint") or k in ("PCICommand","CalRestored","TrimReady"):
                            attempt(key, ("cards", i, "probe", k), value+1)
                    attempt(key, ("cards", i, "probe","JointArchived"), False)
                    attempt(key, ("cards", i, "serviceID" if key.startswith("host-") else "registry_id"), None)
            for key, wrong in (("accepted", True), ("choice", 33), ("stage","archive"),
                               ("holdoff", True), ("origin",1), ("listener",None)):
                attempt("AB-rejected-2", (key,), wrong)
            for i, name in enumerate("ab"):
                attempt("AB-rejected-2", ("evidence","bindings",i), "0x0")
                for section in ("table","trim","front"):
                    attempt("AB-rejected-2", ("evidence",name,section), {})
                words = load("AB-rejected-2")["evidence"][name]["words"]
                for index in (0,1,-1):
                    attempt("AB-rejected-2", ("evidence",name,"words",index), words[index]^1)
    print("Verified the completed predecessor, dual stop evidence and", count, "refusals")


if __name__=="__main__":
    main(sys.argv[1])
