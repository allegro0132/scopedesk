"""Check linked groups, independent DAC readbacks and virtual NI reports offline."""
from copy import deepcopy
import json
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from tools.verify_desk_series import CHOICES, audit, check_ni, check_request
from tools.verify_desk_setup import identical
from tools.check_threshold import check_steps, predict


def verify(root=None):
    source = json.loads((ROOT / "docs/v277-desk-series.json").read_bytes())
    previews = json.loads((ROOT / "docs/v277-desk-levels.json").read_bytes())
    assert len(source["jointSeries"]) == len(source["originalCode"]) == len(previews) == 4
    assert identical(source["totals"], dict(armsPerCard=4, recordsPerCard=16, pages=1696,
                     physicalReads=22059, splitWindows=11, waitedSeeks=0, signedCodes=337911808,
                     intervals=24, maxDeltaTicks=0))
    if root is not None:
        assert identical(audit(root, ni=True), source)
    failures = 0

    def refuse(fn, *args):
        nonlocal failures
        try:
            fn(*args)
        except ValueError:
            failures += 1
        else:
            raise AssertionError("accepted modified " + fn.__name__)

    def changes(obj):
        for key, value in obj.items():
            if type(value) is bool:
                bad = int(value)
            elif type(value) in (int, float):
                bad = value + 1
            elif type(value) is str:
                bad = value + "!"
            elif type(value) is list:
                bad = value[:-1]
            else:
                continue
            yield dict(obj, **{key: bad})

    for i, (channel, rising, level, key) in enumerate(CHOICES):
        record = source["jointSeries"][i]
        preview = previews[i]
        ni = source["originalCode"][i]
        n = i + 1
        command = f"pass={n} choice={key}\n".encode()
        check_request(277, record, preview, n, command)
        check_ni(ni, record)
        if root is not None:
            check_steps(preview, predict(root, 277, "A", channel, rising, str(level),
                                        records=True, adc=True, desk=True))
        for bad in (0, -1, 5, True, float(n)):
            refuse(check_request, 277, record, preview, bad, command)
        for bad in (command[:-1], command + command, command + b"\x00"):
            refuse(check_request, 277, record, preview, n, bad)
        for other in range(4):
            if other != i:
                refuse(check_request, 277, source["jointSeries"][other], preview, n, command)
                refuse(check_request, 277, record, previews[other], n, command)
                refuse(check_ni, source["originalCode"][other], record)
        for k in ("triggerChoice", "triggerInput", "jointPass", "version", "recordsPerCard", "armsPerCard",
                  "sharedTrigger", "levelMV", "rising", "backplane", "fixture", "externalInputs", "internalStep",
                  "calibrated", "relativeDelayVerified", "physicalChannelsVerified", "timebaseVerified"):
            refuse(check_request, 277, dict(record, **{k: None}), preview, n, command)
        for section in ("selected", "edge", "rearm"):
            for changed in changes(preview[section]):
                refuse(check_steps, dict(preview, **{section: changed}), preview)
        for bad in (float("nan"), float("inf"), False, 1e6):
            for k in ("activeMV", "rearmMV"):
                changed = dict(preview["selected"], **{k: bad})
                refuse(check_request, 277, record, dict(preview, selected=changed), n, command)
        for side in (0, 1):
            for changed in changes(ni["cards"][side]):
                comparison = deepcopy(ni)
                comparison["cards"][side] = changed
                refuse(check_ni, comparison, record)
            for k in ("pages", "anchors", "seams", "physicalReads", "splitWindows", "retainedBytes"):
                altered = deepcopy(record)
                altered["summaries"][side][k] += 1
                refuse(check_request, 277, altered, preview, n, command)
        for changed in changes(ni):
            refuse(check_ni, changed, record)
    print("Four consecutive dual-card groups, four comparator settings, eight NI traces,", failures, "refusals")


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) > 2:
        raise SystemExit("usage: python3 -B tests/check_desk_series.py [archive]")
    verify(Path(sys.argv[1]) if len(sys.argv) == 2 else None)
