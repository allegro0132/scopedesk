"""Replay the open controls, cable loopbacks and operator-documented P6139B measurements."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
from uuid import UUID

if __package__:
    from . import probe_waveform as wave, verify_probe_burst as burst, verify_ring
    from .verify_desk_setup import identical, verify
    from .verify_session import require
else:
    import probe_waveform as wave, verify_probe_burst as burst, verify_ring
    from verify_desk_setup import identical, verify
    from verify_session import require


def digest(value):
    return sha256(json.dumps(value, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()).hexdigest()


def verify_member(item, ordinal, sw, card, expected_lanes, folder, version, passive):
    key, api = (1000,0x5160011f) if version == 292 else (10000,0x5160011e)
    r, p, c, b, y = (item[k] for k in ("status", "preview", "clock", "budget", "pfi1"))
    s, f = r["stats"], r["front"]
    fields = verify_ring.control(r, 652, (s["firstEndUS"], None, s["firstProgress"]),
                                 (None, None, s["lastProgress"]), s)
    require(r["origin"] == c["origin"] == b["origin"] == "directDMA" and
            r["card"] == p["card"] == c["card"] == b["card"] == card and
            r["probeVersion"] == c["version"] == b["version"] == version and
            r["registryID"] == b["registryID"] == hex(sw["registryID"]) and
            r["sha256"] == c["frameSHA256"] == b["frameSHA256"] and
            f["binding"] == sw["serviceID"] == p["binding"] and p["tableSHA256"] == f["tableSHA256"] and
            fields["RingClosed"] == fields["RingRound"] == ordinal and
            fields["StreamDivisor"] == c["divisor"] == b["divisor"] == p["divisor"] == 500 and
            s["frames"] == s["matches"]+1 == s["lastPublished"] == c["latches"] == b["frames"] == 652 and
            s["retainedBytes"] == b["retainedBytes"] == burst.RETAINED and not b["stoppedEarly"] and
            s["firstReceiveUS"] < s["lastReceiveUS"] < item["elapsedUS"], "wrong controller or card")
    require(identical(p["clock"], dict(api=api, centers=fields["RingFrontOffset0"] |
            fields["RingFrontOffset1"] << 16, divisor=500, frontKey=key, limit=652, method=258059, normalADC=1,
            ratio=0x02000000 | 500, registry=sw["registryID"], round=ordinal, source=4, steps=15)), "clock plan")
    require(identical(y["trigger"], f["pfi1"]) and identical(y["startGroups"], burst.starts(f["pfi1"])) and
            all(y[k] is False for k in ("timebaseVerified","voltageVerified","inputMappingVerified")),
            "invalid gate metadata")
    windows = [y[k] for k in ("before", "active", "after")]
    for win, expected in zip(windows, ([], expected_lanes, [])):
        require(win["groups"] == burst.GROUPS and win["nominalGroupPeriodUS"] == 0.4 and
                win["nominalPeriodGroups"] == 2500 and len(bytes.fromhex(win["retainedSHA256"])) == 32 and
                [l["lane"] for l in win["lanes"]] == [0,1,2,3] and
                all(l["groups"] == burst.GROUPS and l["railSamples"] == 0 for l in win["lanes"]) and
                win["candidateLanes"] == expected == [l["lane"] for l in win["lanes"] if l["candidate"]],
                "unexpected response")
    require(y["matchedLanes"] == expected_lanes == burst.matched(*windows), "wrong on/off response")
    result = dict(card=card, onsetUS=fields["PFI1StartUS"], durationUS=fields["PFI1StopUS"]-fields["PFI1StartUS"],
                  checks=fields["PFI1Checks"], routeEcho=fields["PFI1Echo"], restored=True, frames=652,
                  frameSHA256=r["sha256"], matchedLanes=expected_lanes, retainedBytes=s["retainedBytes"],
                  activeCodes=[[l["lowQuartileCode"], l["highQuartileCode"]] for l in windows[1]["lanes"]])
    if folder:
        path = folder/(card+".pxstream")
        recorded, measured, _ = burst.inspect(path)
        # Swift serializes integral floating point numbers as integers.
        require(identical(recorded, r) and measured == y, "independent ADC result differs")
        if expected_lanes:
            analysis, traces = wave.verify(path)
            require(analysis["frameSHA256"] == r["sha256"] and analysis["estimatedInput"] == expected_lanes[0],
                    "calibration or input disagreement")
            if passive:
                require(not any(l["railSamples"] for l in analysis["lanes"]), "clipped input")
                result["probe"] = wave.p6139b(analysis, traces)
            result["fullTrace"] = [dict((k,v) for k,v in l.items() if k not in ("risingGroups","fallingGroups"))
                                   for l in analysis["lanes"]]
    return fields, result


def audit(root, library, *, version=291, p6139b=False, open_control=False):
    require(not open_control or version == 292 and p6139b, "unsupported open control")
    require(version in (291,292) and (version == 291 or p6139b), "unknown wiring series")
    def read(name):
        path = root/(name+".json")
        require(path.resolve(strict=True) == path and path.is_file() and path.stat().st_size <= 4*1024**2,
                "missing or oversized receipt")
        return json.loads(path.read_bytes())

    require(root.is_dir() and root.resolve(strict=True) == root.absolute() and
            (open_control or library is not None and library.is_dir() and
             library.resolve(strict=True) == library.absolute()), "unsafe directory")
    setup = verify(root, version=version, probe_loopback=version == 291)
    require(identical(read("verified-setup"), setup), "setup changed")
    old, previous = read("analog-complete"), read("host-analog-complete")
    rounds, ids = [], set()
    series = [("open","open"),("A","coax-ch1"),("B","coax-ch1")]
    if version == 292:
        series = [("open","p6139b-open")]
        if not open_control:
            series.append(("A","p6139b-ch0"))
    elif p6139b:
        # v291 did not store a factor. Bind the separate operator note to
        # the fourth run only, never infer attenuation from waveform height.
        note = read("attachment-4")
        require(identical(note, dict(round=4, driverWiringToken="coax-ch0",
                connection="PFI 1 to P6139B probe tip, probe BNC to same-card CH 0",
                input=0, probe="P6139B", attenuation=10, card="A", scopeInputOhms=1000000,
                scopeRangeMV=10000, scopeFilterMHz=20, source="operator", autoDetected=False,
                voltageVerified=False)), "missing operator note")
        series.append(("A","coax-ch0"))
    for n, (connection, wiring) in enumerate(series,1):
        passive = version == 292 or n == 4
        x = read(f"burst-{n}")
        files = read(f"artifacts-{n}")
        out, host = read(f"{n}-end"), read(f"{n}-final")
        require(identical(host,read(f"host-{n}-end")) and out["adc_alignment_ok"] is True and
                host["adcAlignmentOK"] is True and not host["errors"] and not out["errors"] and
                len(host["cards"]) == len(out["cards"]) == len(x["records"]) == 2, "incomplete inventories")
        require(x["storage"] == "memory" and x["simultaneous"] is False and x["outputCards"] == "AB" and
                x["wiring"] == wiring and
                2*burst.RETAINED < x["storedBytes"] < 52*1024**2, "unexpected capture mode")
        folder = None
        if n == 1:
            require(not any(k.startswith("archive") for k in x) and files["unchanged"] is True and
                    files["countBefore"] == files["countAfter"], "control was saved")
        else:
            token = x["archiveID"]
            require(token == str(UUID(token)).upper() == files["archiveID"] and token not in ids and
                    files["unchanged"] is False and files["countBefore"]+6 == files["countAfter"] and
                    x["archiveTiming"]["waveforms"] == 2 and x["archiveUS"] > 0, "bad archive evidence")
            ids.add(token)
            folder = library/token
            require(folder.resolve(strict=True) == folder and folder.is_dir(), "wrong archive")
        rows = []
        for i, card in enumerate("AB"):
            before, after, sw = old["cards"][i], out["cards"][i], host["cards"][i]
            lanes = [0,2] if passive else [1,3]
            change, row = verify_member(x["records"][i], n, sw, card, lanes if connection==card else [],
                                        folder, version, passive)
            p = before["probe"] | change
            require(identical(after,before | {"probe":p}) and identical(sw,previous["cards"][i] | {"probe":p}) and
                    change["RingPrevious"] == before["probe"].get("StreamStable",0) and p["PCICommand"] == 0 and
                    p["PFI1Restored"] == p["StreamRestored"] == p["StreamIdle"] == 1 and p["StreamStopped"] == 65535 and
                    not any(v for k,v in p.items() if k.endswith(("Failure","Retained"))), "state or cleanup mismatch")
            rows.append(row)
        rounds.append(dict(round=n, connection=connection, saved=folder is not None, cards=rows,
                           receiptSHA256=digest(x), closedSHA256=digest(out)))
        old, previous = out, host
    result = dict(version=version, output="PFI1", input="CH1", ohms=1000000, rangeMV=10000, coupling="DC",
                bandwidthMHz=20, nominalGroupNS=400, storage="memory", simultaneous=False,
                  externalTimebaseVerified=False, externalVoltageVerified=False, rounds=rounds)
    if p6139b:
        if version == 291:
            result["rounds"] = rounds[:3]
            result.update(parentSHA256=digest(result), attachmentSHA256=digest(note), rounds=rounds[3:])
        else:
            result["rangeMV"] = 1000
        if open_control:
            result.update(input=None, probeConnected=False, preset="P6139B", presetFactor=10)
        else:
            result.update(input="CH0", operatorProbe="P6139B", attenuation=10, autoDetected=False)
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("receipts", type=Path)
    parser.add_argument("library", type=Path, nargs="?")
    parser.add_argument("--version", type=int, choices=(291,292), default=291)
    parser.add_argument("--p6139b", action="store_true")
    parser.add_argument("--open-control", action="store_true", help="check just the v292 disconnected first round")
    args = parser.parse_args()
    if args.library is None and not args.open_control:
        parser.error("missing recording library")
    data = audit(args.receipts,args.library, version=args.version, p6139b=args.p6139b,
                 open_control=args.open_control)
    print(json.dumps(data, indent=2, sort_keys=True, allow_nan=False))
