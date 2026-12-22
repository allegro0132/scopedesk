"""Check saved independent SD200 monitor receipts against the NI reader.

The replay is offline. It reads only a completed, versioned archive and
the hash-pinned NI libraries. The preview is the final 3840-group block,
not an estimate of statistics over the entire recording.
"""
import argparse
from pathlib import Path
import json
import sys

from trace_stream_fetch import Recovered
from verify_front_stream import content, read, require, verify_binding
from verify_preview import verify as verify_preview
from verify_ring import inspect, same as exact, bulk_clock, BULK_SIZE, LARGE_SIZE, EIGHT_SIZE, DOUBLE_SIZE, STEP, OVERLAP
from verify_stream_codes import measurement, ordinary_clock, same
from verify_stream_levels import read as read_levels


def recording(root, version, card, number, session, reader):
    tag = f"v{version}-stream-front" + ("" if number == 1 else f"-{number}")
    name = tag.replace(f"v{version}-", f"v{version}-{card}-")
    path = content(root / tag, card + ".pxstream")
    desk = read(root, name + "-desk.json")
    preview = verify_preview(path, desk)
    require(exact(preview, read(root, name + "-preview-check.json")), "saved preview summary")
    codes, report, state, info = measurement(path)
    require(ordinary_clock(report, state) and report["probeVersion"] == version
            and report["card"] == card and state["RingRound"] == number
            and state["StreamClockSteps"] == 31 and not info["stoppedEarly"],
            "expected complete, ordinary dual-input monitor run")
    row = session.get("recordings", {}).get(desk["sessionID"], {}).get(card)
    width = state.get("RingWindowBytes")
    logical = info["frames"]
    if width in (BULK_SIZE,LARGE_SIZE, EIGHT_SIZE):
        _, _, logical, target = bulk_clock(report,state)
        require(row and row.get("windowBytes")==width and row.get("logicalWindows")==logical==target,
                "bulk monitor accounting")
    elif width == DOUBLE_SIZE:
        logical *= 2
        require(version >= 268 and number == 1 and row and row.get("windowBytes") == 61696
                and row.get("logicalWindows") == logical == 652
                and state["RingWindowBytes"] == 61696, "wide monitor accounting")
    require(row and row["frames"] == info["frames"] and row["frameSHA256"] == report["sha256"]
            and row["groups"] == codes["groups"] == logical * 3840
            and logical == preview["index"] + 1 and preview["groups"] == 3840,
            "session, file and last window disagree")
    require(same(read(root, name + "-stats.json"), codes), "saved code statistics")
    levels = read_levels(path)
    require(same(read(root, name + "-levels.json"), levels), "saved level statistics")
    level, = levels
    require([x["input"] for x in level["lanes"]] == [0, 1, 0, 1]
            and level["tableSHA256"] == session["calibration"][card]["sha256"]
            and level["binding"] == report["front"]["binding"] and level["unit"] == "mV-est",
            "front-end or table mismatch")

    ni = Recovered(reader)
    again, _, _ = inspect(path, retained_block=ni.take)
    require(exact(again, report), "recording changed during verification")
    hashes, totals = ni.close(codes)
    samples = desk["preview"]
    stats = report["stats"]
    duration = stats["lastReceiveUS"] - stats["firstReceiveUS"]
    size = stats["retainedBytes"]
    require(duration > 0 and size == ni.groups * 8, "invalid receive interval")
    # The first window has arrived at the start of this interval. Do not
    # count its bytes as if it had also been transferred during the interval.
    result = dict(card=card, round=number, seconds=report["seconds"], divisor=level["divisor"],
                frames=stats["frames"], groups=ni.groups, frameSHA256=report["sha256"],
                tableSHA256=level["tableSHA256"], niArraySHA256=hashes,
                clockSteps=[samples["clock"]["steps"], state["StreamClockSteps"]],
                offsetDAC=[k["offsetDAC"] for k in level["scales"]],
                wholeMeanCodes=[v / ni.groups for v in totals],
                railHits=sum(k["atMinRail"] + k["atMaxRail"] for k in codes["lanes"]),
                wholeMeanMV=[k["meanMV"] for k in level["lanes"]],
                lastMeanMV=[k["mean"] for k in samples["estimates"]],
                lastWindow=preview, maxMasterUS=stats["maxMasterUS"],
                hostIntervalUS=duration, hostMBPerSecond=(size - (width-OVERLAP if width else STEP)) / duration)
    if width:
        result.update(logicalWindows=logical, windowBytes=width)
    return result


def audit(root, version, reader):
    session = verify_binding(root, version)
    require(exact(read(root, f"v{version}-session.json"), session), "changed session receipt")
    rows = []
    for number in range(1, len(session["recordings"]) + 1):
        for card in "AB":
            result = recording(root, version, card, number, session, reader)
            print(card, number, result["frames"], "windows checked", file=sys.stderr, flush=True)
            rows.append(result)
    require(rows and len(set(r["frameSHA256"] for r in rows)) == len(rows), "duplicate recording")
    return dict(version=version, origin="directDMA", reports=rows, codes=sum(4*r["groups"] for r in rows),
                windows=sum(r["frames"] for r in rows), previewCodes=15360*len(rows),
                railHits=sum(r["railHits"] for r in rows), timebaseVerified=False,
                voltageVerified=False, physicalChannelsVerified=False, synchronized=False)


def main():
    if not __debug__:
        sys.exit("The NI replay requires assertions")
    from trace_fetch import Settings, Normal
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("packages", type=Path)
    parser.add_argument("archive", type=Path)
    parser.add_argument("version", type=int)
    args = parser.parse_args()
    user, kernel = Settings(args.packages).compute(3, 1, True)
    require(user == (1, 1, 10, 2, 2, 2) and kernel == (4, 2, 2), "unexpected NI format")
    result = audit(args.archive / f"verified-v{args.version}", args.version, Normal(args.packages))
    print(json.dumps(dict(result, niSettings=user, kernelSettings=kernel), indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
