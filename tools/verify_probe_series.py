"""Verify a completed, local four-round dual-probe binding before building again."""

import json
from pathlib import Path
from uuid import UUID

from . import verify_paired as pair
from .verify_desk_setup import identical


def require(ok, message):
    if not ok:
        raise ValueError("paired probes: " + message)


def local(path):
    require(path.is_absolute() and path.resolve(strict=True) == path and path.is_file(), "nonlocal file")
    return path


def read(path):
    require(local(path).stat().st_size < 1 << 20, "oversized metadata")
    return json.loads(path.read_bytes())


def audit(root, library, cards):
    """No field is synthesized for the current cards or a future connection."""
    directory = Path(library)
    end = read(root / "paired-end.json")
    host = read(root / "paired-host.json")
    require(identical(cards, end["cards"]) and len(cards) == len(host["cards"]) == 2 and
            host["errors"] == end["errors"] == [] and
            all(host[k] is True for k in ("adcAlignmentOK", "capabilitiesOK", "identityOK", "probeOK")) and
            all(end[k] is True for k in ("adc_alignment_ok", "capabilities_ok", "identity_ok", "probe_ok")),
            "independent snapshots disagree")
    ids, bindings = [], []
    for index, (item, signed) in enumerate(zip(cards, host["cards"])):
        p = item["probe"]
        require(item["port"] == signed["port"] == index + 2 and
                item["registry_id"] == hex(signed["registryID"]) and signed["serviceID"] > 0 and
                identical(p, signed["probe"]) and p["ProbeVersion"] == 292 and p["PCICommand"] == 0 and
                all(p.get(k) == 1 for k in ("CalReady", "TrimReady", "AnalogReady", "CalRestored",
                                             "TrimRestored", "PatternMatched", "PatternRestored", "RecheckRestored")) and
                p["Recheck"] == 2 and p["AnalogRangeMV"] == 1000 and p["AnalogBandwidthMHz"] == 20 and
                not any(v for k, v in p.items() if k.endswith(("Failure", "Retained"))) and
                not any(k.startswith(("Fast", "Stream", "Ring", "Input", "PFI1", "Rolling", "Manual", "Edge"))
                        for k in p), "board is not idle or has another acquisition")
        ids.append(item["registry_id"])
        bindings.append(hex(signed["serviceID"]))
    require(len(set(ids)) == len(set(bindings)) == 2, "duplicate service")
    close = read(root / "paired-close.json")
    session = Path(close["file"]).parent.name
    wiring = ("open", "same-a0-b1-10x", "split-a0-b1-10x", "swap-a0-b1-10x")
    prior, tables, last, count = None, None, None, 0
    for number in range(4, 0, -1):
        require(str(UUID(session)).upper() == session, "invalid session name")
        folder = directory / session
        note = read(folder / "paired-probes.json")
        if number == 4:
            require(identical(note, close), "wrong terminal session")
        path = local(folder / "AB.pxjoint")
        with path.open("rb") as f:
            src = pair.header(f.read(pair.HEADER), burst=True)["source"]
            f.seek(0)
            report = pair.verify(f)
        expected = dict(command="desk-p6139b-pair", version=292, round=number,
                        registryIDs=ids, bindings=bindings, file=str(path), declaredWiring=wiring[number-1],
                        externalInputs=[] if number == 1 else ["A0:10x", "B1:10x"], inputOhms=1_000_000,
                        rangeMVpp=1000, bandwidthMHz=20, coupling="DC", internalStep="A1 rising 0 mV",
                        backplane="PXI_Trig0", pfiOutputRequested=False, wiringVerified=False,
                        relativeDelayVerified=False, referenceTicks=report["referenceTicks"],
                        dataSHA256=[row["dataSHA256"] for row in report["summaries"]])
        if number > 1:
            expected["previousSession"] = session = note["previousSession"]
        require(identical(expected, note) and report["version"] == 292 and report["jointPass"] == number and
                src["bindings"] == bindings and report["registryIDs"] == ids and report["triggerChoice"] == 34 and
                report["frontPresets"] == [1000, 1000] and report["triggerInput"] == "A1" and
                report["recordsPerCard"] == 4 and report["armsPerCard"] == 1, "header or digest mismatch")
        cache = [[src[k][f] for f in ("trim", "table", "front")] for k in "ab"]
        refs = [r[-1] for r in report["referenceTicks"]]
        if number == 4:
            last = refs
            tables = cache
            for i, item in enumerate(cards):
                r = report["referenceTicks"][i]
                proof = pair.registry(i, report["summaries"][i]["physicalReads"], 34, 1000, 292, burst=True)
                proof.update(JointPass=4, JointPrevious=report["previousReferenceTicks"][i],
                             JointFirst=r[0], JointLast=r[-1], JointArchived=1)
                require(identical(proof, {k: v for k, v in item["probe"].items() if k.startswith("Joint")}),
                        "wrong terminal publication")
        else:
            require(identical(refs, prior) and identical(tables, cache), "rearm or front-end history")
        prior = report["previousReferenceTicks"]
        count += sum(s["physicalReads"] for s in report["summaries"])
    require(prior == [0, 0], "unexpected initial cursor")
    return dict(version=292, rounds=4, capturesPerCard=16, physicalReads=count, last=last)
