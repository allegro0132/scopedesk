"""Verify one in-process, two-receiver launch check without opening a driver."""
import argparse
import contextlib
import io
import json
from pathlib import Path
from hashlib import sha256

if __package__:
    from .verify_desk_setup import DeskEvidence, identical
    from .verify_calibration import validate, LOGICAL_BYTES
    from .verify_launch import check_pair, check_predecessor
    from .verify_session import require
else:
    from verify_desk_setup import DeskEvidence, identical
    from verify_calibration import validate, LOGICAL_BYTES
    from verify_launch import check_pair, check_predecessor
    from verify_session import require


def calibrated(root, version, count=2):
    require(type(count) is int and 0 <= count <= 2, "invalid table count")
    session = DeskEvidence(root, version)
    with contextlib.redirect_stdout(io.StringIO()):
        session.preparation()
    data = dict(probeVersion=version, ports=[2, 3], transport="inProcess",
                services=session.read("link-prepared")["services"], negativeClientTests=2,
                referenceSource="PXI_Clk10", calibration={}, boundaries=["prepared"])
    require(identical(session.read("link-prepared"), session.read("link-before-analog")),
            "new service before calibration")
    for name, rid in zip("AB"[:count], session.ids):
        record = session.read(name+"-calibration")
        require(identical(record, session.read(name+"-calibration-cache")), "table cache changed")
        image = validate(record, name, rid, version)
        fields = dict(CalBase=record["offset"], CalChanges=record["changes"], CalCount=LOGICAL_BYTES,
                      CalReady=1, CalFailure=0, CalMatched=63, CalUniform=record["uniform"], CalRestored=1)
        require(len(image) == LOGICAL_BYTES and not session.last[name].keys() & fields.keys(),
                "unexpected table read")
        session.last[name].update(fields)
        key = "calibration-"+name.lower()
        session.boundary(key)
        require(identical(session.read("link-prepared"), session.read("link-"+key)),
                "driver changed during calibration")
        data["boundaries"].append(key)
        data["calibration"][name] = dict(sha256=record["sha256"], bytes=len(image), checked=6)
    return session, data


def before_start(root, version):
    session, data = calibrated(root, version)
    initial = session.read("desk-start-before")
    check_predecessor(initial, session.last, session.ids, version)
    for screen in initial["screening"]:
        rows = screen["directions"]
        require(len(rows) == 4 and all(type(r["input"]) is int and type(r["rising"]) is bool
                                     for r in rows) and
                {(r["input"], r["rising"]) for r in rows} == {(i, s) for i in (0,1) for s in (True, False)},
                "missing or repeated threshold path")
        for r in rows:
            require(identical(r, dict(input=r["input"], rising=r["rising"], checked=102, usable=102,
                                      flagged=0, issueMask=0, unresolved=0)), "threshold screening failed")
    require(identical(session.read("link-prepared"), session.read("link-before-start")),
            "driver changed before start")
    data.update(screeningPerCard=408, started=False)
    return session, data


def audit(root, version):
    session, data = before_start(root, version)
    expected, result = check_pair(session.read("desk-start-before"), session.last, session.read("AB-start"),
                                  session.read("AB-start-cache"), session.read("desk-start"), session.ids, version)
    session.last.update(expected)
    session.boundary("paired-start")
    require(identical(session.last, expected) and
            identical(session.read("link-prepared"), session.read("link-after-start")),
            "post-start receiver disagreement")
    data["boundaries"].append("paired-start")
    raw = session.read("AB-start")
    encoded = json.dumps(raw, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()
    selectors = []
    for name in "AB":
        row = expected[name]
        selectors.append(dict(card=name, before=row["LaunchBefore"], setup=row["LaunchAfterSetup"],
                              selected=row["LaunchSelected"], confirmed=row["LaunchConfirm"],
                              released=row["LaunchReleased"], quiet=row["LaunchQuiet"],
                              moving=row["LaunchProgress"], pins=row["LaunchPins"], final=row["LaunchFinal"],
                              pciCommand=row["PCICommand"]))
    data.update(selectors=selectors, receiptSHA256=sha256(encoded).hexdigest(),
                started=True, pairedStart=result, phaseVerified=False, externalStartVerified=False,
                waveformBytes=0, pinOutputTested=False)
    return data


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--version", type=int, required=True)
    args = parser.parse_args()
    print(json.dumps(audit(args.root, args.version), indent=2, allow_nan=False))
