"""Exercise the shared host timeline without hardware, using a complete pair."""
import argparse
import copy
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_duo import verify_with_reports
from tools.verify_duo_pulse import inspect, timeline, FIXED


def check(path, fixture):
    transfers = [None, None]

    def observe(i, frame):
        if transfers[i] is None:
            transfers[i] = list(FIXED.unpack_from(frame)[2:4])

    data, reports = verify_with_reports(path, fixture=fixture, observe_frame=observe)
    sample = data["index"], reports, transfers
    view = timeline(*sample)
    assert inspect(path, fixture=fixture) == dict(view, manifestSHA256=data["manifestSHA256"],
                                                frameSHA256=data["index"]["frameSHA256"])
    assert [r["pulseCount"] for r in view["cards"]] == [1, 0]
    assert view["pulseCommandUS"][0] - view["cards"][1]["armedUS"] == view["start"]["waitAfterBArmUS"]
    assert view["cards"][0]["firstDMAUS"][0] >= view["outputDisabledUS"]
    invalid = 0

    def reject(key, value):
        nonlocal invalid
        args = copy.deepcopy(sample)
        item = args
        for name in key[:-1]:
            item = item[name]
        item[key[-1]] = value
        try:
            timeline(*args)
        except ValueError:
            invalid += 1
        else:
            raise AssertionError(key)

    reject((0, "format"), "SD200U03")
    reject((0, "probeVersion"), 277)
    reject((0, "requestedSeconds"), 20 if view["requestedSeconds"] != 20 else 900)
    reject((0, "divisor"), 1250)
    reject((0, "timebaseVerified"), True)
    for key, value in (("triggerShared", False), ("phaseVerified", True)):
        reject((0, "timing", key), value)
    for key, value in (("pulses", True), ("pulses", 0), ("source", "B"), ("route", "PFI"),
                       ("waitAfterBArmUS", -1), ("pulseWritesUS", -1)):
        reject((0, "timing", "start", key), value)
    for i, card in enumerate("AB"):
        reject((1, i, "card"), "AB"[1-i])
        reject((1, i, "registryID"), reports[1-i]["registryID"])
        reject((1, i, "pairedArm", "beginUS"), 0)
        reject((2, i, 0), 1)
        reject((2, i, 1), 0)
        reject((2, i, 1), 1 << 60)
        words = reports[i]["sharedStart"]["words"]
        for index in (0, 1, 12, 13, 19, 20, 21, 22, 23, 24, 27, 29, 31):
            reject((1, i, "sharedStart", "words", index), 0)
        for bit in range(24):
            reject((1, i, "sharedStart", "words", 24), words[24] ^ (1 << bit))
        for tag in (0, 0x51, 0x60, 0x67, 0xff):
            reject((1, i, "sharedStart", "words", 24), (words[24] & ~0xff000000) | (tag << 24))
    print("AB", view["requestedSeconds"], "s, first transfers after release,", invalid, "rejections")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("file", type=Path)
    parser.add_argument("--fixture", action="store_true")
    args = parser.parse_args()
    check(args.file, args.fixture)
