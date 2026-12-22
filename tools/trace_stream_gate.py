"""Recheck D6250 comparator-start streams with NI-SCOPE 26.8's normal reader.

This local replay verifies the sample order in the two arrays returned by
the original reader. It cannot prove a physical input label or edge time.
"""
import argparse
import json
from pathlib import Path
import sys

from trace_fetch import Normal, Settings
from trace_stream_fetch import Recovered
from verify_stream_codes import measurement, duo_measurement, require
from verify_duo import verify as verify_duo
from verify_stream_levels import verified_front
from verify_ring import inspect


def check(reader, path, fixture):
    codes, report, _, _ = measurement(path, fixture)
    levels = verified_front(path.parent, codes, report.get("front"), False, report=report)
    edge = levels.get("start")
    require(edge and not edge["expired"] and edge["seconds"] == 20 and codes["divisor"] == 6250
            and [v["columns"] for v in levels["scales"]] == [[0, 2], [1, 3]],
            "expected a checked two-input passive-start stream")
    original = Recovered(reader)
    reread, _, _ = inspect(path, fixture=fixture, retained_block=original.take)
    require(reread == report, "stream changed during NI replay")
    hashes, totals = original.close(codes)
    return dict(card=report["card"], tag=edge["tag"], groups=codes["groups"],
                triggerInput=edge["comparator"]["input"], rising=edge["comparator"]["rising"],
                frameSHA256=report["sha256"], planSHA256=edge["planSHA256"], columnSums=totals,
                niArraySHA256=hashes)


def check_duo(reader, path, fixture):
    decoded = duo_measurement(path, fixture)
    index = decoded["index"]
    require(index["format"] == "SD200U03" and index["timing"]["start"]["pulses"] == 0
            and index["divisor"] == 6250, "expected a D6250 analog pair")
    raw = [inspect(path.parent/(name+".pxstream"), fixture, paired=True)[0] for name in "AB"]
    levels = [verified_front(path.parent, codes, front, True, report=report)
              for report, codes, front in zip(raw, decoded["cards"], index["fronts"])]
    step = index["timing"]["start"]["comparatorKey"] in (8193, 8194, 8259, 8260)
    if step:
        require(all(v.get("streamInputLayout") == "unknown" and "scales" not in v for v in levels),
                "expected raw-only internal step")
    else:
        require(all([f["columns"] for f in row["scales"]] == [[0, 2], [1, 3]] for row in levels),
                "unexpected passive layout")
    require("start" in levels[0] and "start" not in levels[1], "unexpected source")
    edge = levels[0]["start"]
    readers = [Recovered(reader), Recovered(reader)]
    reread = verify_duo(path, fixture=fixture, retained_block=lambda i, block: readers[i].take(block))
    require(reread["manifestSHA256"] == decoded["manifestSHA256"] and
            [r["sha256"] for r in raw] == index["frameSHA256"], "duo changed during NI replay")
    for i, codes in enumerate(decoded["cards"]):
        hashes, totals = readers[i].close(codes)
        yield dict(card=codes["card"], tag=raw[i]["front"]["fields"]["RingFrontGate"],
                   groups=codes["groups"], triggerCard="A", triggerInput=edge["comparator"]["input"],
                   rising=edge["comparator"]["rising"], frameSHA256=raw[i]["sha256"],
                   planSHA256=levels[i]["planSHA256"], columnSums=totals, niArraySHA256=hashes)


def main():
    if not __debug__:
        sys.exit("NI replay requires assertions")
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("packages", type=Path)
    cli.add_argument("streams", type=Path, nargs="+")
    cli.add_argument("--fixture", action="store_true")
    args = cli.parse_args()
    user, kernel = Settings(args.packages).compute(3, 1, True)
    require(user == (1, 1, 10, 2, 2, 2) and kernel == (4, 2, 2), "unexpected NI format")
    reader = Normal(args.packages)
    runs = []
    for path in args.streams:
        if path.name == "AB.pxduo":
            runs.extend(check_duo(reader, path, args.fixture))
        else:
            runs.append(check(reader, path, args.fixture))
    print(json.dumps(dict(niSettings=user, kernelSettings=kernel, fixture=args.fixture,
                          checkedCodes=sum(x["groups"] * 4 for x in runs),
                          columnsByArray=[[0, 2], [1, 3]], timebaseVerified=False,
                          physicalChannelsVerified=False, voltageVerified=False, recordings=runs),
                     sort_keys=True, allow_nan=False))


if __name__ == "__main__":
    main()
