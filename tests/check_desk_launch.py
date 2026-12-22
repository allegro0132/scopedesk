"""Exercise the in-process launch verifier in memory with simulated handoffs.

Uses an existing setup only for cold checks and calibration. No hardware
commands or files representing a successful measurement are produced.
"""
from copy import deepcopy
import json
from pathlib import Path
import sys
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_desk_launch import DeskEvidence, audit, calibrated
from tools.verify_calibration import LOGICAL_BYTES
from tools.verify_launch import published


def check(root, fixture, version=277):
    session, _ = calibrated(root, version, 0)
    source = session.read("desk-front")
    setup = dict(source, adjusted=0, reports=0, frontResponses=[])
    original = DeskEvidence.read
    prepared = session.read("host-prepared")
    inventory = session.read("prepared")
    link = session.read("link-prepared")
    initial = {}
    prior = deepcopy(session.last)

    def snapshot(name, rows, docs):
        for prefix, origin in (("", inventory), ("host-", prepared)):
            docs[prefix+name] = dict(origin, cards=[dict(row, probe=deepcopy(rows[k]))
                                                   for k,row in zip("AB", origin["cards"])])

    for name in "AB":
        record = session.read(name+"-calibration")
        prior[name].update(CalBase=record["offset"], CalChanges=record["changes"], CalCount=LOGICAL_BYTES,
                           CalReady=1, CalFailure=0, CalMatched=63, CalUniform=record["uniform"], CalRestored=1)
        stage = "calibration-"+name.lower()
        snapshot(stage, prior, initial)
        initial["link-"+stage] = link
    initial["link-before-start"] = initial["link-after-start"] = link
    initial["desk-start-before"] = setup
    rejected = 0
    examples = json.loads(fixture.read_bytes())
    assert len(examples) == 2
    for sample in examples:
        simulated = deepcopy(initial)
        rows = deepcopy(prior)
        for name, rid, report in zip("AB", session.ids, sample["cards"]):
            report["registryID"] = rid
            report["words"][1] = report["words"][33] = int(rid,16)
            rows[name].update(published(report))
        simulated["AB-start"] = sample
        simulated["AB-start-cache"] = sample
        simulated["desk-start"] = dict(setup, startCheck=sample)
        snapshot("paired-start", rows, simulated)

        def run(key="", value=None):
            def read(obj, label):
                if label == key:
                    return deepcopy(value)
                if label in simulated:
                    return deepcopy(simulated[label])
                return original(obj, label)
            with patch.object(DeskEvidence, "read", read):
                return audit(root, version)

        def reject(k, value):
            nonlocal rejected
            try:
                run(k, value)
            except ValueError:
                rejected += 1
            else:
                raise AssertionError(k)

        valid = run()
        assert valid["started"] and valid["pairedStart"]["waveformBytes"] == 0
        assert valid["phaseVerified"] is False
        for name in ("link-calibration-a", "link-calibration-b", "link-before-start", "link-after-start"):
            reject(name, dict(link, services=link["services"][::-1]))
        for key in ("adjusted", "reports", "tables", "edgeWindows"):
            reject("desk-start-before", dict(setup, **{key:setup[key]+1}))
        for i, name in enumerate("AB"):
            key = name+"-calibration-cache"
            reject(key, dict(session.read(key), version=version-1))
            screen = deepcopy(setup)
            screen["screening"][i]["directions"][0]["usable"] = 101
            reject("desk-start-before", screen)
            for k in ("pulseCount", "stoppedBytes", "registryID"):
                altered = deepcopy(sample)
                altered["cards"][i][k] = None
                reject("AB-start-cache", altered)
            for prefix in ("host-", ""):
                for key in ("LaunchConfirm", "LaunchProgress", "PCICommand", "CalRestored", "LaunchPulsed"):
                    copy = deepcopy(simulated[prefix+"paired-start"])
                    copy["cards"][i]["probe"][key] += 1
                    reject(prefix+"paired-start", copy)
            for stage in ("calibration-a","calibration-b","paired-start"):
                copy = deepcopy(simulated["host-"+stage])
                copy["cards"][i]["serviceID"] += 1
                reject("host-"+stage, copy)
        reject("desk-start", dict(setup, startCheck=dict(sample, waveformBytes=8)))
    print(len(examples), "simulated launch exchanges,", rejected, "invalid reports rejected")


if __name__ == "__main__":
    if not __debug__ or len(sys.argv)!=3:
        raise SystemExit("usage: check_desk_launch.py SETUP_DIRECTORY launch.json")
    check(Path(sys.argv[1]), Path(sys.argv[2]))
