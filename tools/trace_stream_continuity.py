"""Verify ScopeDesk all-sample output across retained blocks and ring wraps.

The NI-SCOPE 26.8 x86-64 functions run in isolated memory. The Swift log
comes from SD200Tests --stream-pairs on the same complete saved recordings.
"""
import argparse
import json
from pathlib import Path
import sys

from trace_fetch import Normal, Settings
from trace_stream_fetch import Recovered
from verify_duo import verify_with_reports
from verify_ring import inspect, require


def fingerprints(path):
    lookup = {}
    for line in path.read_text().splitlines():
        if not line.startswith("StreamPairs "):
            continue
        tag, card, divisor, key, count, pages, scale, head, tail = line.split()
        require(tag == "StreamPairs" and len(key) == 64 and key not in lookup and
                card in ("A", "B") and scale in ("true", "false"), "invalid reader log")
        lookup[key] = (card, int(divisor), int(count), int(pages), scale, [head, tail])
    require(lookup, "no Swift results")
    return lookup


def trace(packages, native, paths):
    fmt, kernel = Settings(packages).compute(3, 1, True)
    require(fmt == (1, 1, 10, 2, 2, 2) and kernel == (4, 2, 2), "unexpected NI format")
    reader = Normal(packages)
    seen = fingerprints(native)
    files = []

    def append(report, stats, replay, duo):
        card, version = report["card"], report["probeVersion"]
        seconds = report["seconds"]
        require((duo, version, seconds) in ((True, 179, 20), (True, 277, 20), (True, 278, 20), (True, 279, 20), (True, 280, 20), (False, 186, 180)),
                "use a v179, v277, v278, v279 or v280 pair or the v186 circular streams")
        rate = 6250 if duo else 1250
        wraps = stats.get("slotRollovers", 0)
        require(wraps == (0 if duo else 5) and stats["groups"] == replay.groups > 0, "retained length")
        require(all(sum(h.values()) == replay.groups for h in replay.hist), "incomplete column")
        windows, partial = divmod(replay.groups, 3840)
        require(partial == 0 and stats["frames"] == windows + 3*wraps, "wrap duplicates")
        digests = [c.hexdigest() for c in replay.hashes]
        frame = report["sha256"]
        require(frame in seen, "missing or repeated Swift member")
        identity, divider, count, pages, scale, output = seen.pop(frame)
        require((card, rate, replay.groups*2, (windows+31)//32, digests) ==
                (identity, divider, count, pages, output), "Swift and NI arrays differ")
        files.append(dict(card=card, version=version, seconds=seconds, pairedRecording=duo,
                          divisor=rate, frameSHA256=frame, niArraySHA256=digests, windows=windows,
                          physicalReads=stats["frames"], rollovers=wraps, groups=replay.groups,
                          pages=pages, scaleAvailable=scale=="true"))
        print(version, card, windows, "windows", wraps, "wraps", count, "codes per input",
              file=sys.stderr, flush=True)

    for path in paths:
        if path.suffix == ".pxduo":
            left, right = Recovered(reader), Recovered(reader)
            index, reports = verify_with_reports(path, retained_block=lambda i, b: (left, right)[i].take(b))
            for i, stream in enumerate((left, right)):
                append(reports[i], index["cards"]["AB"[i]], stream, True)
        else:
            require(path.suffix == ".pxstream", "stream type")
            stream = Recovered(reader)
            report, _, stats = inspect(path, retained_block=stream.take)
            append(report, stats, stream, False)
    require(not seen, "unused Swift results")
    return dict(files=files, niSettings=fmt, kernelSettings=kernel,
                comparedCodes=sum(r["groups"]*4 for r in files),
                sampleOrderVerified=False, timebaseVerified=False,
                physicalChannelsVerified=False, voltageVerified=False, phaseVerified=False)


if __name__ == "__main__":
    if not __debug__:
        sys.exit("assertions required")
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("packages", type=Path)
    ap.add_argument("native", type=Path)
    ap.add_argument("paths", type=Path, nargs="+")
    args = ap.parse_args()
    print(json.dumps(trace(args.packages, args.native, args.paths), indent=2, sort_keys=True))
