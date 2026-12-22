"""Match archived v229 previews and all eight disconnected input receipts.
The adjacent levels are calculated, not programmed. This test requires no PCI access.
"""
import argparse
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.check_threshold import check, check_steps, predict, read
from tools.verify_calibration import validate
from tools.verify_input import decode
from tools.verify_sense import identical


def run(folder):
    plans = {}
    receipts = {}
    for card, mode, req, width, path in (
        ("A", "stream", "101.125", "h5", {}),
        ("A", "record", "101.125", "h5", dict(center=(-2, 1), ac="0", load="1")),
        ("B", "record", "-86.25", "auto", {}),
    ):
        prefix = f"v229-{card}-"
        saved = read(folder / f"{prefix}preview-{mode}.json")
        summary = predict(folder, 229, card, int(card == "B"), card == "A", req, width,
                          records=mode == "record", steps=True, **path)
        selected = summary["selected"]
        check(saved, selected)
        for key, delta in (("lower", -1), ("upper", 1)):
            neighbor = summary[key]
            assert (neighbor["activeMV"] - saved["activeMV"]) * delta > 0
            assert neighbor["nominalUV"] not in summary["sameEdgeUV"]
        plans[f"{card}-{mode}"] = summary
        if mode != "record":
            continue

        table = read(folder / (prefix+"calibration.json"))
        image = validate(table, card, saved["registryID"], 229)
        receipts[card] = []
        for attempt in range(1, 5):
            key = prefix+"input"+(f"-{attempt}" if attempt > 1 else "")
            report = read(folder / (key+"-desk.json"))["result"]["report"]
            assert identical(read(folder / (key+"-cache.json")), report)
            proof = decode(report["words"], image, card, saved["registryID"], 229, saved["rangeMV"], 0,
                           band=saved["qualifiedBandwidthMHz"])
            assert identical(proof, report)
            fields = proof["fields"]
            assert fields["InputArm"] == attempt and fields["InputTarget"] == 16
            assert fields["InputMaster"] == fields["InputRecords"] == fields["InputTransfers"] == 0
            assert fields["InputRestored"] == 1 and fields["InputFailure"] == 0
            assert proof["levelMV"] * 1000 == saved["nominalUV"]
            assert all(proof[k] == saved[k] for k in ("tableSHA256", "input", "rising", "lowDAC", "highDAC"))
            receipts[card].append(dict(arm=attempt, waitUS=proof["waitUS"], key=proof["key"],
                                       lowDAC=proof["lowDAC"], highDAC=proof["highDAC"]))

    # At zero offset the same card has neighboring nominal settings with
    # the same active code and two different rearm codes.
    example = predict(folder, 229, "A", 0, True, "101", "h5", records=True, steps=True, ac="0")
    assert example["sameEdgeUV"] == [100500, 101000] and example["samePairUV"] == [101000]
    check_steps(json.loads(json.dumps(example)), example)
    return dict(session=229, matchingPreviews=plans, quietReceipts=receipts, zeroOffsetExample=example,
                neighborsCalculatedOnly=True, externalVoltageVerified=False)


if __name__ == "__main__":
    if not __debug__:
        sys.exit("assertions required")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("folder", type=Path)
    print(json.dumps(run(parser.parse_args().folder), indent=2, sort_keys=True, allow_nan=False))
