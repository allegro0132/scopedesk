"""Compare v224 C++ record settings with the independent calibration decoder.

Read two archived numeric tables and feed them only to the record_levels
test model built from tests/record_levels.cpp. No device or host access.
"""

import argparse
from collections import Counter
from hashlib import sha256
import json
from pathlib import Path
import struct
import subprocess
import sys

if __package__:
    from .verify_calibration import require, validate
    from .verify_sense import record_selector, settings
    from .check_threshold import read
else:
    from verify_calibration import require, validate
    from verify_sense import record_selector, settings
    from check_threshold import read

SPANS = (50, 100, 200, 500, 1000, 2000, 5000, 10000, 20000, 50000)
BANDS = (20, 175, 300)
COUNT = 408 * 1001


def paths():
    for span in SPANS:
        for band in BANDS:
            for channel in (0, 1):
                for up in (False, True):
                    for route in range(4 if span <= 5000 else 2):
                        yield span, band, channel, up, route


def check(code_stream, image, name):
    require(len(code_stream) == COUNT*16, "table output length")
    rows = struct.iter_unpack("<4I", code_stream)
    denied, ties, points, distinct = Counter(), 0, 0, []
    widest = 0
    example = []
    for span, band, channel, up, route in paths():
        side = channel + 2*int(not up)
        held = (route & 1) << (8+channel) | (route >> 1) << (10+channel)
        inputs = ((span, band),) * 2
        active, previous = [], None
        old = set()
        for step in range(-500, 501):
            key, bias, low, high = next(rows)
            expected = record_selector(step, inputs, side, 0, held)
            require((key, channel, up, step*span//2, 0) == expected, "threshold key")
            try:
                plan, volts, _, _ = settings(image, span, key, band, version=224, receive=True)
            except ValueError as exc:
                require(str(exc) == "centered thresholds" and route < 2 and
                        0 < abs(step) < 200 and step % 5 and not any((bias, low, high)),
                        "unexplained comparator rejection")
                denied[abs(step)] += 1
                continue
            require((plan["offsetDAC"][channel], plan["lowDAC"], plan["highDAC"]) == (bias, low, high)
                    and plan["input"] == channel and plan["rising"] is up
                    and plan["levelMV"] == step*span/2000, "DAC, mode or nominal level")
            code = high if up else low
            if previous is not None:
                require(previous <= code, "inverted code order")
                widest = max(widest, code-previous)
                ties += int(code == previous)
            if step % 5 == 0:
                old.add(code)
            if span == 1000 and band == 20 and route == 0 and channel == 0 and up:
                example.append((step, code, volts[1]*1000))
            active.append(code)
            previous = code
            points += 1
        require(len(old) == 201 and len(set(active)) > len(old), "lost original code")
        distinct.append(len(set(active)))
    require(points + sum(denied.values()) == COUNT and len(distinct) == 408
            and ties + sum(distinct) == points, "accounting")
    request = 101.125

    def nearest(stride):
        def metric(item):
            step, _, actual = item
            return abs(actual-request), abs(step*0.5-request), abs(step), step
        step, code, actual = min((e for e in example if e[0] % stride == 0), key=metric)
        return dict(nominalMV=step/2, highDAC=code, activeMV=actual, errorMV=actual-request)

    return dict(card=name, gridPoints=COUNT, accepted=points, rejected=COUNT-points, paths=len(distinct),
                guardCountsByAbsoluteStep=dict(sorted(denied.items())), adjacentTies=ties,
                oldCodesPerPath=201, minCodesPerPath=min(distinct), maxCodesPerPath=max(distinct),
                largestCodeStep=widest, codeSHA256=sha256(code_stream).hexdigest(),
                tableSHA256=sha256(image).hexdigest(),
                example=dict(input=0, rising=True, rangeMV=1000, bandMHz=20, impedanceOhms=1000000,
                             coupling="DC", requestedMV=request, automaticHysteresis=True,
                             prior=nearest(5), current=nearest(1)))


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("model", type=Path)
    cli.add_argument("archive", type=Path)
    cli.add_argument("--version", type=int, required=True)
    args = cli.parse_args()
    cards = []
    ids = set()
    for name in "AB":
        item = read(args.archive / f"v{args.version}-{name}-calibration.json")
        image = validate(item, name, item["registryID"], args.version)
        ids.add(item["registryID"])
        result = subprocess.run([args.model, "--codes"], input=image, stdout=subprocess.PIPE,
                                check=True, timeout=90)
        cards.append(check(result.stdout, image, name))
    require(len(ids) == len({c["tableSHA256"] for c in cards}) == 2, "independent tables")
    print(json.dumps(dict(session=args.version, gridVersion=224, applied=False, voltageVerified=False,
                          source="archived-tables", cards=cards), indent=2, sort_keys=True, allow_nan=False))


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
        sys.exit("Invalid record threshold comparison: "+str(exc))
