"""Audit hardware receipts for sequential in-memory streams, without PCI access.

The signed process checks each sample before releasing its immutable image.
Only the small status, clock and preview receipts survive process exit. This
audit reconciles those receipts to the two independent registry snapshots.
It cannot replay samples that the user chose not to save.
"""
import argparse
import hashlib
import json
from pathlib import Path

if __package__:
    from .verify_desk_setup import identical, verify
    from .verify_ring import DEADLINE, GUARD, OVERLAP, SPAN, STEP, LARGE_PERIOD, EIGHT_PERIOD, TURN_PERIOD, bulk_seconds, bulk_version, turn_deadline, control
    from .verify_session import require
else:
    from verify_desk_setup import identical, verify
    from verify_ring import DEADLINE, GUARD, OVERLAP, SPAN, STEP, LARGE_PERIOD, EIGHT_PERIOD, TURN_PERIOD, bulk_seconds, bulk_version, turn_deadline, control
    from verify_session import require

# Frames, divider, ordinary blocks per physical read, external method.
MODES = {"wide": (326, 500, 2, 258096), "80": (163, 125, 16, 258097),
         "100": (204, 100, 16, 258098), "125": (255, 80, 16, 258099),
         "200": (407, 50, 16, 258100),
         "4s-80": (655, 125, 16, 258101), "4s-100": (817, 100, 16, 258102),
         "4s-125": (1021, 80, 16, 258103), "4s-200": (1634, 50, 16, 258104),
         "4s-250": (518, 40, 64, 258105), "4s-333": (691, 30, 64, 258106),
         "4s-400": (829, 25, 64, 258107), "4s-500": (1039, 20, 64, 258108),
         "4s-200-8m": (108, 50, 256, 258109), "4s-400-8m": (219, 25, 256, 258110),
         "4s-500-8m": (276, 20, 256, 258111), "1s-667-8m": (91, 15, 256, 258112)}


def sections(n, d, units):
    if n not in TURN_PERIOD:
        return n, 0
    period = TURN_PERIOD[n]
    require(4*d == 5*period and units == (256 if n in EIGHT_PERIOD else 64 if n in LARGE_PERIOD else 16), "bulk circular profile")
    ns = STEP*units//8*period
    blocks = (bulk_seconds(n)*1_000_000_000+ns-1)//ns
    turns = blocks*STEP*units//SPAN
    require(blocks+3*turns == n, "bulk physical read count")
    return blocks, turns


def digest(x):
    return hashlib.sha256(json.dumps(x, sort_keys=True, separators=(",", ":"), allow_nan=False).encode()).hexdigest()


def distribution(item, count, first=1, floor=0):
    """Check the reported sum against all three nearest-rank quantiles."""
    require(set(item) == {"count", "totalUS", "medianUS", "p95US", "peakUS", "peakWindow"} and
            all(type(v) is int for v in item.values()) and item["count"] == count and
            first <= item["peakWindow"] < first+count, "timing population")
    m, p, h = (item[key] for key in ("medianUS", "p95US", "peakUS"))
    require(floor <= m <= p <= h, "timing order")
    i, j = (count-1)//2, (95*count-1)//100
    lo = i*floor + (j-i)*m + (count-1-j)*p + h
    hi = (i+1)*m + (j-i)*p + (count-1-j)*h
    require(lo <= item["totalUS"] <= hi, "timing sum")
    return item["totalUS"]


def timing(r, b, n, d, units):
    """Disjoint times from the driver clock. The PCI master interval is
    contained in each fetch, never added on top. The pre-latch interval
    also includes previous-window checks, publication and pacing.
    """
    s = r["stats"]
    stride = units*STEP
    period = 4*d//5
    frame_ns = stride//8*period
    end = s["lastEndUS"]
    elapsed = end-s["firstEndUS"]
    blocks, turns = sections(n, d, units)
    limit = turn_deadline(n) if turns else DEADLINE*period//1000
    ceiling = 8000*limit//period if turns else SPAN
    require(b["timebaseVerified"] is False and b["paired"] is False and b["circular"] is bool(turns) and
            b["rollovers"] == turns and b["projections"] == [] and
            0 < s["firstEndUS"] == b["firstEndUS"] < end == b["lastEndUS"] < limit and
            0 < b["peakOutstanding"] == s["peakOutstanding"] <= max(4, 64//units) and
            b["deadlineUS"] == limit and b["remainingUS"] == limit-end and
            b["nominalBlockNS"] == frame_ns and b["excessElapsedNS"] == elapsed*1000-(blocks-1)*frame_ns,
            "invalid elapsed time or slot budget")
    guard = GUARD+64
    first = s["firstProgress"]-stride-OVERLAP-guard
    last = s["lastProgress"]-blocks*stride-OVERLAP-guard
    require(0 <= b["minLeadBytes"] == s["minMargin"]-guard <= min(first, last) and
            b["firstLeadBytes"] == first and b["lastLeadBytes"] == last and
            max(first, last) <= b["maxLeadBytes"] < SPAN-stride-OVERLAP-guard and
            s["lastProgress"] < ceiling, "invalid board margin")
    before = distribution(b["beforeCursor"], n)
    cursor = distribution(b["cursorRead"], n)
    after = distribution(b["afterCursor"], n)
    fetch = distribution(b["fetch"], n, floor=1)
    master = distribution(b["master"], n)
    require(before+cursor+after+fetch == end and
            distribution(b["blockInterval"], blocks-1, first=2, floor=1) == elapsed and
            master == s["totalMasterUS"] <= fetch and b["master"]["peakUS"] == s["maxMasterUS"] and
            all(b["master"][k] <= b["fetch"][k] for k in ("medianUS", "p95US", "peakUS")),
            "inconsistent bus, fetch or interval time")
    return dict(blockBytes=stride, nominalBlockNS=frame_ns, firstToLastUS=elapsed,
                beforeLatchUS=before, latchUS=cursor, afterLatchUS=after, masterUS=master,
                otherFetchUS=fetch-master, lastEndUS=end, remainingUS=limit-end,
                p95FetchUS=b["fetch"]["p95US"], peakFetchUS=b["fetch"]["peakUS"],
                p95IntervalUS=b["blockInterval"]["p95US"], peakIntervalUS=b["blockInterval"]["peakUS"],
                minLeadBytes=b["minLeadBytes"], maxLeadBytes=b["maxLeadBytes"],
                lastLeadBytes=last, maxOutstanding=b["peakOutstanding"], slots=max(4, 64//units))


def audit(root, version, modes, *, include_timing=False):
    require(root.is_dir() and root.resolve(strict=True) == root.absolute(), "unsafe receipt directory")
    require((version == 280 and modes == ["wide"]) or
            (version in (281, 282, 283, 284, 285, 286, 287, 288, 289, 290, 291, 292, 293, 294, 295, 296, 297, 298, 299, 300, 301, 302, 303, 304, 305, 306, 307, 308, 309) and 0 < len(modes) <= 16 and all(k in MODES and k != "wide" and
             version >= bulk_version(MODES[k][0]) and
             (MODES[k][0] in TURN_PERIOD or not i or MODES[modes[i-1]][0] not in TURN_PERIOD)
             for i, k in enumerate(modes))),
            "unknown host/profile sequence")

    def read(name):
        f = root / (name + ".json")
        require(f.is_file() and not f.is_symlink() and f.stat().st_size <= 2**22, "missing or oversized receipt")
        return json.loads(f.read_bytes())

    setup = verify(root, version=version)
    old = read("analog-complete")
    initial = read("host-analog-complete")
    require(identical(setup, read("verified-setup")), "setup evidence changed")
    results = []
    for ordinal, mode in enumerate(modes, 1):
        n, d, units, method = MODES[mode]
        step = units * STEP
        blocks, turns = sections(n, d, units)
        key = mode if version == 280 else f"{ordinal}-{mode}"
        final, host = read(key + "-end"), read(key + "-final")
        require(identical(host, read("host-" + key + "-end")) and final["adc_alignment_ok"] is True and
                host["adcAlignmentOK"] is True and not final["errors"] and not host["errors"] and
                all(len(x["cards"]) == 2 for x in (old, initial, final, host)), "inventory disagreement")
        files = read("ram-artifacts" if version == 280 else "artifacts-" + key)
        require(files["unchanged"] is True and files["countBefore"] == files["countAfter"], "recording library changed")
        data = read("ram-" + key)
        require(set(data) == {"records", "simultaneous", "storage", "storedBytes"} and
                data["storage"] == "memory" and data["simultaneous"] is False and len(data["records"]) == 2 and
                0 < data["storedBytes"] - 2*(16384+n*(step+592)) < 8*1024**2, "unexpected export or size")
        measurements = []
        for i, name in enumerate("AB"):
            x = data["records"][i]
            r, b, p, c = (x[k] for k in ("status", "budget", "preview", "clock"))
            s, front = r["stats"], r["front"]
            before, after, sw = old["cards"][i], final["cards"][i], host["cards"][i]
            # The signed host has already audited every bracketing read.
            # These aggregate receipts give only the first completion as
            # an upper bound on the time of its first cursor observation.
            fields = control(r, n, (s["firstEndUS"], None, s["firstProgress"]),
                             (None, None, s["lastProgress"]), s)
            expected = before["probe"] | fields
            require(identical(after, before | {"probe": expected}) and identical(expected, sw["probe"]) and
                    identical(sw, initial["cards"][i] | {"probe": expected}) and expected["PCICommand"] == 0 and
                    not any(v for k, v in expected.items() if k.endswith(("Failure", "Retained"))) and
                    expected["RingClosed"] == expected["RingRound"] == ordinal and
                    expected["RingPrevious"] == before["probe"].get("StreamStable", 0), "identity or shutdown")
            require(r["origin"] == b["origin"] == c["origin"] == "directDMA" and
                    r["probeVersion"] == b["version"] == c["version"] == version == expected["ProbeVersion"] and
                    r["registryID"] == b["registryID"] == after["registry_id"] == hex(sw["registryID"]) and
                    r["card"] == b["card"] == c["card"] == p["card"] == name and r["seconds"] == b["seconds"] == bulk_seconds(n) and
                    r["sha256"] == b["frameSHA256"] == c["frameSHA256"] and len(bytes.fromhex(r["sha256"])) == 32 and
                    c["divisor"] == p["divisor"] == b["divisor"] == d and
                    b["logicalWindows"] == p["target"] == p["index"]+1 == blocks*units and
                    n == s["matches"]+1+turns == s["lastPublished"] == s["frames"] == c["latches"] == b["frames"] and
                    b["stoppedEarly"] is False and b["retainedBytes"] == s["retainedBytes"] == step*blocks and
                    p["binding"] == front["binding"] == sw["serviceID"] and p["tableSHA256"] == front["tableSHA256"] and
                    p["groups"] == 3840 and p["unit"] == "mV-est" and not p["timebaseVerified"] and
                    not p["voltageVerified"] and not p["physicalChannelsVerified"], "rate, front end or receipt")
            f = front["fields"]
            require(identical(p["clock"], dict(api=0x51600000+version-5, divisor=d, frontKey=1000, limit=n,
                    method=method, normalADC=1, ratio=0x02000000 | d, registry=sw["registryID"], round=ordinal,
                    source=4, steps=15, centers=f["RingFrontOffset0"] | f["RingFrontOffset1"] << 16)), "live clock")
            phases = timing(r, b, n, d, units)
            require(0 <= s["firstReceiveUS"] < s["lastReceiveUS"] < x["elapsedUS"], "receive timestamps")
            nominal = 10_000_000_000 // d
            rate = step*(blocks-1)*1_000_000 // (s["lastEndUS"]-s["firstEndUS"])
            received = step*(blocks-1)*1_000_000 // (s["lastReceiveUS"]-s["firstReceiveUS"])
            require(b["payloadBytesPerSecond"] == rate and x["hostBytesPerSecond"] == received and
                    b["nominalBytesPerSecond"] == nominal and b["master"]["totalUS"] == s["totalMasterUS"] and
                    b["master"]["peakUS"] == s["maxMasterUS"] and x["elapsedUS"] > s["lastReceiveUS"], "throughput")
            measurements.append(dict(card=name, payloadBytesPerSecond=rate, hostBytesPerSecond=received,
                payloadBytes=blocks*step, elapsedUS=x["elapsedUS"], nominalBytesPerSecond=nominal,
                frames=n, overlaps=s["matches"], highWater=s["peakOutstanding"],
                medianMasterUS=b["master"]["medianUS"], medianFetchUS=b["fetch"]["medianUS"],
                medianPacingUS=b["beforeCursor"]["medianUS"], divider=d))
            if include_timing:
                measurements[-1]["timing"] = phases
        results.append(dict(mode=mode, round=ordinal, cards=measurements, recordingFilesObserved=files["countAfter"],
                            receiptSHA256=digest(data), closedSHA256=digest(final)))
        old = final
    return dict(version=version, storage="memory", simultaneous=False, waveformSaved=False,
                setupSHA256=digest(setup), measurements=results, physicalChannelsVerified=False,
                timebaseVerified=False, voltageVerified=False)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("version", type=int)
    parser.add_argument("modes", nargs="+", choices=MODES)
    parser.add_argument("--timing", action="store_true", help="Include disjoint per-card timing totals")
    args = parser.parse_args()
    print(json.dumps(audit(args.root, args.version, args.modes, include_timing=args.timing), indent=2, sort_keys=True))
