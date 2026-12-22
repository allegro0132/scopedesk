"""Reconcile a complete four-round ScopeDesk experiment without opening a driver.

Each step is a separate arm and requires a new file. The setup is checked
once. Earlier cumulative reports must match prefixes of the final result.
The optional original-code comparisons are read after decoding the actual
device files and are never used for deciding what the driver may do.
"""
import argparse
from pathlib import Path
import json
from math import isfinite
import re

if __package__:
    from .verify_desk_setup import DeskEvidence, identical, verify
    from .verify_paired import receipt_path
    from .verify_session import require
    from .collect_desk import decode
    from .check_threshold import predict, check_steps
else:
    from verify_desk_setup import DeskEvidence, identical, verify
    from verify_paired import receipt_path
    from verify_session import require
    from collect_desk import decode
    from check_threshold import predict, check_steps

CHOICES = ((0, True, 0, 33), (1, False, 0, 36), (0, False, 10, 43), (1, True, -10, 26))


def fields(data, **expected):
    require(type(data) is dict and all(k in data and identical(data[k], v) for k, v in expected.items()),
            "unexpected value in " + ", ".join(expected))


def check_request(version, report, preview, number, request):
    require(type(number) is int and 1 <= number <= len(CHOICES) and type(version) is int and version == 277,
            "invalid group or version")
    src, rising, level, key = CHOICES[number-1]
    require(request == f"pass={number} choice={key}\n".encode(), "changed request")
    fields(report, version=version, jointPass=number, triggerChoice=key, triggerInput="A"+str(src),
           rising=rising, levelMV=level, armsPerCard=1, recordsPerCard=4, sharedTrigger=True,
           internalStep=True, backplane="PXI_Trig0", fixture=False, externalInputs=False,
           calibrated=False, relativeDelayVerified=False, timebaseVerified=False, physicalChannelsVerified=False)
    fields(preview, physicalChannelsVerified=False)
    selected = preview["selected"]
    fields(selected, acquisition="records", applied=False, card="A", input=src, rising=rising,
           version=version, voltageVerified=False, requestedUV=level*1000, nominalUV=level*1000,
           impedanceOhms=1000000, bandwidthMHz=20, qualifiedBandwidthMHz=20, rangeMV=1000,
           centerSteps=0, coupling="DC", registryID=report["registryIDs"][0], shared=False,
           stepUV=500, step=level*2, pathKey=1000,
           tableSHA256=report["tableSHA256"][0], hysteresisPercent=0, presetField=1000)
    fields(preview["edge"], inside=True)
    fields(preview["rearm"], inside=True)
    a, b = selected["activeMV"], selected["rearmMV"]
    require(all(type(x) in (int, float) and isfinite(x) for x in (a, b)) and abs(a-level)<1
            and -100 < b < 100 and (b < a if rising else b > a), "unexpected predicted thresholds")
    require(len(report["summaries"]) == 2 and len(report["intervals"]) == 6, "incomplete four-step record")
    for entry in report["summaries"]:
        fields(entry, pages=212, anchors=4, seams=2748, retainedBytes=84477952)
        splits = entry["splitWindows"]
        require(type(splits) is int and 0 <= splits <= 4 and
                identical(entry["physicalReads"], 2756+splits), "physical DMA split count")


def check_ni(comparison, report):
    fields(comparison, virtual=True, fixture=False, allFrames=True, ni="26.8", externalEdges=0,
           sharedClockVerified=False)
    fields(comparison["backplane"], comparisons=8, measuredEdges=0)
    require(len(comparison["cards"]) == 2, "missing NI card")
    for i, name in enumerate("AB"):
        row = comparison["cards"][i]
        summary = report["summaries"][i]
        n = summary["physicalReads"]
        fields(row, card=name, configuration=319, dmaCalls=n, fetches=n, slots=4,
               splitFrames=summary["splitWindows"], memoryBytes=1<<29, slotBytes=1<<27,
               firstGroups=report["firstGroups"][i], referenceTicks=report["referenceTicks"][i],
               eventWords=20 if i == 0 else 16, fineTime=i == 0, tableSHA256=report["tableSHA256"][i],
               readoutOperations=29*n)
        require(type(row["journalSHA256"]) is str and re.fullmatch("[a-f0-9]{64}", row["journalSHA256"]),
                "invalid NI journal digest")


def audit(root, version=277, *, ni=False):
    evidence = DeskEvidence(root, version)
    require(version == 277, "unsupported ScopeDesk series")
    digests = [evidence.read(k+"-front")["tableSHA256"] for k in "AB"]
    files = [receipt_path(evidence.read(f"AB-desk-{i}"), version, digests, local=True)
             for i in range(1,5)]
    require(all(f.stat().st_nlink == 1 for f in files) and
            len({(f.stat().st_dev, f.stat().st_ino) for f in files}) == len(files), "recording alias")
    result = verify(root, groups=files, version=version)
    reports = result["jointSeries"]
    require(identical(evidence.read("link-before-planning"), evidence.read("link-prepared")),
            "connection changed before previews")
    setup = {k:v for k,v in result.items() if k != "jointSeries"}
    setup.update(armed=False, pairedInventories=setup["pairedInventories"][:-4])
    require(identical(evidence.read("verified-setup"), setup), "setup report changed")
    comparisons = []
    for i, record in enumerate(reports,1):
        channel, rising, level, key = CHOICES[i-1]
        preview = evidence.read(f"preview-{key}")
        # Derive the DAC pair and projected ADC levels again from the
        # actual A table, trim and front end. Do not rely on the UI text.
        check_steps(preview, predict(Path(root), version, "A", channel, rising, str(level),
                                    records=True, adc=True, desk=True))
        check_request(version, record, preview, i,
                      evidence.path(f"request-{i}", ".txt").read_bytes())
        prefix = dict(result, jointSeries=reports[:i], pairedInventories=result["pairedInventories"][:3+i])
        require(identical(prefix, evidence.read(f"verified-series-{i}")), "wrong series prefix")
        if ni:
            p = Path(root)/f"audit-{i}"/"original-ni.json"
            require(p.absolute()==p.resolve(strict=True) and p.is_file() and p.stat().st_size<=1048576,
                    "invalid NI comparison path")
            comparison = decode(p.read_bytes())
            check_ni(comparison, record)
            comparisons.append(comparison)
    summaries = [s for r in reports for s in r["summaries"]]
    intervals = [x for r in reports for x in r["intervals"]]
    result["totals"] = dict(armsPerCard=len(reports), recordsPerCard=sum(r["recordsPerCard"] for r in reports),
                            pages=sum(s["pages"] for s in summaries),
                            physicalReads=sum(s["physicalReads"] for s in summaries),
                            splitWindows=sum(s["splitWindows"] for s in summaries),
                            waitedSeeks=sum(s.get("waitedSeeks",0) for s in summaries),
                            signedCodes=sum(s["retainedBytes"]//2 for s in summaries),
                            intervals=len(intervals), maxDeltaTicks=max(abs(x["ticksA"]-x["ticksB"]) for x in intervals))
    if ni:
        result["originalCode"] = comparisons
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--ni", action="store_true", help="compare all four saved NI emulation reports")
    args = parser.parse_args()
    print(json.dumps(audit(args.root, ni=args.ni), indent=2, allow_nan=False))
