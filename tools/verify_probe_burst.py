"""Offline cross-check for a retained PXIe-5160 PFI 1 gated stream."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import sys

if __package__:
    from . import probe_response, verify_ring
    from .verify_session import require
else:
    import probe_response, verify_ring
    from verify_session import require

GROUPS = 125000
FRAMES = 652
RETAINED = FRAMES * verify_ring.STEP


def starts(pulse):
    # 400 ns per group. Round up to stay entirely within each test interval.
    return [(t*5+1)//2 for t in
            (pulse["startUS"]-60000, pulse["startUS"]+7000, pulse["stopUS"]+10000)]


def matched(before, active, after):
    hits = []
    for lane in active["candidateLanes"]:
        on = active["lanes"][lane]
        low = on["lowQuartileCode"]
        tolerance = max(8, (on["highQuartileCode"]-low)//10)
        quiet = [test["lanes"][lane] for test in (before, after)]
        if on["completeCycles"] >= 45 and all(
                not x["candidate"] and x["railSamples"] == 0 and
                x["highQuartileCode"] - x["lowQuartileCode"] < 16 and
                abs(x["lowQuartileCode"] - low) <= tolerance for x in quiet):
            hits.append(lane)
    return hits


def measure(pulse, data):
    require(len(data) == RETAINED, "expected the exact one-second stream")
    offsets = starts(pulse)
    reports = []
    for start in offsets:
        require(0 <= start and (start+GROUPS)*8 <= len(data), "burst window outside recording")
        block = data[8*start:8*(start+GROUPS)]
        parts = (block[i:i+verify_ring.STEP] for i in range(0, len(block), verify_ring.STEP))
        reports.append(probe_response.analyze(parts, 0.4, GROUPS, sha256(block).hexdigest()))
    return dict(trigger=pulse, startGroups=offsets, before=reports[0], active=reports[1],
                after=reports[2], matchedLanes=matched(*reports), timebaseVerified=False,
                voltageVerified=False, inputMappingVerified=False)


def inspect(path):
    # Cap memory even for a long or invalid stream with the wrong selector.
    require(path.is_file() and not path.is_symlink() and path.stat().st_size ==
            verify_ring.HEADER + FRAMES*(verify_ring.SIZE+336), "expected an ordinary one-second recording")
    data = bytearray()

    def take(block):
        require(len(block) == verify_ring.STEP and len(data)+len(block) <= RETAINED,
                "bad retained block")
        data.extend(block)

    report, fields, details = verify_ring.inspect(path, retained_block=take)
    require(fields.get("PFI1Ready") == 1 and fields["PFI1Restored"] == 1 and
            details["retainedSHA256"] == sha256(data).hexdigest(), "no verified PFI 1 output receipt")
    burst = measure(report["front"]["pfi1"], data)
    return report, burst, data


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("recording", type=Path)
    args = parser.parse_args()
    try:
        r, x, _ = inspect(args.recording)
        print(json.dumps(dict(card=r["card"], frameSHA256=r["sha256"], pfi1=x),
                         allow_nan=False, indent=2))
    except (KeyError, ValueError, OSError, TypeError, IndexError, OverflowError) as error:
        sys.exit("Cannot verify PFI 1 capture: "+str(error))
