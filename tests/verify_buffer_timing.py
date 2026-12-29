"""Read the real C++ to Swift synthetic receipts. Never contacts a driver."""
from copy import deepcopy
import json
from pathlib import Path
import sys

from tools.verify_buffer_timing import verify, overlaps

assert overlaps([(4, 8), (9, 24)], [(3, 4), (8, 9), (10, 12), (15, 26)]) == dict(
    overlappingPairs=2, overlapUS=11, maximumOverlapUS=9)
assert not overlaps([(4, 7)], [(7, 12)])["overlappingPairs"]


def reject(x):
    try:
        verify(x)
    except ValueError:
        return
    raise AssertionError("damaged receipt accepted")


for sub, count in ((".", 1378), ("blocks", 120)):
    source = Path(sys.argv[1]) / sub / "counters.json"
    d = json.loads(source.read_bytes())
    result = verify(d)
    assert result["overlappingPairs"] == count and result["waitedSeeks"] == [1, 1]
    for k in range(len(d["counterFields"])):
        x = deepcopy(d)
        x["counters"][1][1][k] = 0xffffffffffffffff
        reject(x)
    for k in result:
        x = deepcopy(d)
        if isinstance(result[k], list):
            x["transfers"][k][1] += 1
        else:
            x["transfers"][k] += 1
        reject(x)
    # Both engines acquired and completed the same number of bytes.
    # One controller reporting a single interior sample cannot prove overlap.
    x = deepcopy(d)
    for r in x["counters"][1]:
        r[8], r[11] = r[7], r[10]
    reject(x)
    q = x["transfers"]
    q["observed"][1] = 0
    q.update(overlappingPairs=0, overlapUS=0, maximumOverlapUS=0)
    assert not verify(x)["overlappingPairs"]
    print(f"Independent Buffer timing, {count} windows per controller, corruption and single-count case passed")
