"""Independently audit a sealed Live memory window or an idle dual-card bench series.

Only reads local data. The geometric check does not rely on the C driver's
sweep helper. A single receipt is not proof of ADC calibration or continuity
before the retained interval.
"""
import argparse
import array
from hashlib import sha256
import json
import math
from pathlib import Path
import re
import sys

if __package__:
    from .verify_desk_setup import identical, verify
    from . import verify_launch
else:
    from verify_desk_setup import identical, verify
    import verify_launch


STRIDE = 256 << 20
# Keep the assigned v293 selector numbers, including 667 = 0x3ee07.
# Use an integer divisor for every timing and register check.
DIVIDER = {4: 2500, 20: 500, 80: 125, 125: 80, 200: 50, 400: 25, 500: 20, 667: 15, 556: 18, 625: 16,
           250: 40, 278: 36, 526: 19, 588: 17, 263: 38, 270: 37, 370: 27}
PERIOD = {key: div * 4 / 5 for key, div in DIVIDER.items()}
METHOD = {rate: 0x3ee00 + i for i, rate in enumerate(DIVIDER)}
# The first 17 rates also have a two-input selector. Keys are legacy
# rate names, not physical MB/s. D9 was allocated after D8.
SINGLE_DIVIDER = {**DIVIDER, 833: 12, 1000: 10, 1250: 8, 1111: 9}
SINGLE_METHOD = {rate: (0x3ee40+i if i < len(DIVIDER) else 0x3ee80+i-len(DIVIDER))
                 for i, rate in enumerate(SINGLE_DIVIDER)}
PAIR = {4: 0x3ee20, 20: 0x3ee21, 80: 0x3ee22, 200: 0x3ee23, 250: 0x3ee24, 278: 0x3ee25, 263: 0x3ee26, 270: 0x3ee27}
VERSIONS = (293, 294, 295, 296, 297, 298, 299, 300, 301, 302, 303, 304, 305, 306, 307, 308, 309)


def require(ok, reason):
    if not ok:
        raise ValueError("Live " + reason)


def local(path):
    require(path.resolve(strict=True) == path.absolute() and path.is_file(), "invalid file")
    return path


def read(path):
    def unique(pairs):
        result = dict(pairs)
        require(len(result) == len(pairs), "duplicate JSON key")
        return result
    require(local(path).stat().st_size < 1 << 20, "oversized metadata")
    return json.loads(path.read_bytes(), object_pairs_hook=unique)


def geometry(rate, frames):
    block = 491_520 if rate < 200 else 7_864_320
    ordinary = STRIDE // block
    # At a wrap two tail transfers and two head transfers replace one
    # ordinary transfer. Only the second head may contribute to history.
    laps, index = divmod(frames - 1, ordinary + 3)
    require(index < ordinary, "stopped during turn")
    start = laps * STRIDE + index * block
    return start, start + block


def receipt(r, *, paired=False):
    ints = ("version round rate capacityBytes retainedBytes acquiredBytes firstGroup droppedFromHistory "
            "frames laps peakOutstanding maximumMasterUS startCursor previousStop finalCursor stopCursor "
            "elapsedUS elapsedHostUS").split()
    numbers = ("nominalBytesPerSecond", "measuredBytesPerSecond", "sampleIntervalNS")
    extra = {"backlog"} if type(r.get("version")) is int and r["version"] >= 296 else set()
    if paired:
        extra.add("launch")
        if "parallelDMA" in r:
            extra.add("parallelDMA")
    single = "sampledInput" in r
    if single:
        require(not paired and type(r["sampledInput"]) is int and r["sampledInput"] in (0, 1)
                and r.get("version") == 309, "single input")
        extra.add("sampledInput")
    if "resizeFloor" in r:
        extra.add("resizeFloor")
    require(set(r) == {*ints, *numbers, "centers", "card", "registryID", "restored", *extra} and
            all(type(r[k]) is int and 0 <= r[k] < 1 << 64 for k in ints) and
            all(type(r[k]) in (int, float) and math.isfinite(r[k]) for k in numbers), "receipt types")
    rate, frames, capacity = r["rate"], r["frames"], r["capacityBytes"]
    if "parallelDMA" in r:
        m = r["parallelDMA"]
        require(type(m) is dict and set(m) == {"measured", "overlapping", "overlapUS", "maximumUS"} and
                all(type(x) is int and x >= 0 for x in m.values()), "DMA overlap fields")
        n, maximum, total = m["overlapping"], m["maximumUS"], m["overlapUS"]
        require(n <= m["measured"] <= frames and maximum < 30000 and maximum <= r["maximumMasterUS"] and
                total <= r["elapsedUS"] and ((n == maximum == total == 0) or
                (n and maximum and maximum+n-1 <= total <= maximum*n)), "DMA overlap bounds")
    divisors = SINGLE_DIVIDER if single else DIVIDER
    minimum = 20 if rate < 200 else 24
    require(r["card"] in ("A", "B") and re.fullmatch("0x[1-9a-f][0-9a-f]{0,15}", r["registryID"]) and
            r["version"] in VERSIONS and (r["version"] >= 296 or rate not in (556, 625)) and
            (r["version"] >= 300 or rate not in (250, 278, 526, 588)) and
            (r["version"] >= 303 or rate not in (263, 270)) and (r["version"] >= 309 or rate != 370) and
            1 <= r["round"] <= 65535 and rate in divisors and
            capacity in {1 << v for v in range(minimum, 32)} and 1 <= frames <= 0x3fffff00 and
            1 <= r["peakOutstanding"] <= min(frames, 4) and 0 < r["maximumMasterUS"] < 250000 and
            r["restored"] is True and type(r["centers"]) is list and len(r["centers"]) == 2 and
            all(type(x) is int and 0 < x < 65535 for x in r["centers"]), "request or restoration")
    start, total = geometry(rate, frames)
    floor = r.get("resizeFloor", 0)
    if "resizeFloor" in r:
        require(type(floor) is int and floor > 0 and floor % 2048 == 0 and
                1 << minimum <= total - floor < capacity, "invalid resize boundary")
    retained = min(total - floor, capacity)
    require(r["acquiredBytes"] == total and r["retainedBytes"] == retained and
            r["firstGroup"] * 8 == r["droppedFromHistory"] == total - retained and
            r["laps"] == total // STRIDE, "retention or turn count")
    require((r["previousStop"] == 0) == (r["round"] == 1) and
            all(r[k] % 64 == 0 for k in ("previousStop", "startCursor", "finalCursor", "stopCursor")) and
            64 <= r["startCursor"] < total - start + 4416 and
            total + 4416 <= r["finalCursor"] <= r["stopCursor"] < start + STRIDE - 4096, "cursor")
    if paired:
        event = r["launch"]
        require(type(event) is dict and set(event) == {"words"} and r["version"] >= 298 and
                r["peakOutstanding"] == 1 and rate in PAIR, "unexpected paired profile")
        v = event["words"]
        check = verify_launch.start(v, r["card"], r["registryID"], r["version"], stream=True, live_frames=frames,
                                    live_rearm=r["version"] >= 301 and r["previousStop"] > 0)
        require(v[26] >> 32 == v[27] & 0xffffffff == 0xc03 and
                check["progressBytes"][-1] <= r["startCursor"] and v[31] - v[12] >= r["elapsedUS"] and
                v[31] - v[30] <= r["elapsedHostUS"], "start versus rolling run")
    if "backlog" in extra:
        lag = r["backlog"]
        require(type(lag) is dict and set(lag) == {"latestBytes", "peakBytes"} and
                all(type(v) is int and v >= 0 and v % 64 == 0 for v in lag.values()), "backlog fields")
        initial = total - start + 4416
        now, peak = lag["latestBytes"], lag["peakBytes"]
        require(now <= peak < STRIDE - 4096 - initial and (frames > 1 or now == peak) and
                now < r["finalCursor"] - total - 4416 and peak < r["finalCursor"] - initial,
                "backlog geometry")
    divisor = divisors[rate]
    window_us = 400000 if single and rate == 4 else 250000
    require(0 < r["elapsedUS"] < frames * window_us and r["elapsedHostUS"] > 0 and
            r["sampleIntervalNS"] == divisor * 2 / 5 and
            math.isclose(r["nominalBytesPerSecond"], (5e9 if single else 1e10) / divisor, rel_tol=1e-14) and
            math.isclose(r["measuredBytesPerSecond"], total * 1e6 / r["elapsedUS"], rel_tol=1e-14),
            "timing or rate")
    method = SINGLE_METHOD[rate]+0x20*r["sampledInput"] if single else (PAIR if paired else METHOD)[rate]
    ratio = (0x01000000 | 2*divisor) if single else (0x02000000 | divisor)
    return dict(Method=method, Round=r["round"], Frames=frames,
                Raw=r["finalCursor"], Stop=r["stopCursor"], Previous=r["previousStop"], Bytes=total,
                HighWater=r["peakOutstanding"], Restored=1, Retained=0, Stage=18, Issue=0, Failure=0,
                ErrorAt=0, ErrorValue=0, Clock=31, Ratio=ratio,
                Front=1000, Offset0=r["centers"][0], Offset1=r["centers"][1], Returned=1, Ready=1)


def joint(first, second):
    a, b = (r["launch"]["words"] for r in (first, second))
    ends = a[12] + first["elapsedUS"], b[12] + second["elapsedUS"]
    require(first["card"] == "A" and second["card"] == "B" and
            all(first[k] == second[k] for k in ("version", "frames", "rate", "capacityBytes",
                                                "retainedBytes", "firstGroup", "acquiredBytes", "elapsedHostUS")) and
            first.get("parallelDMA") == second.get("parallelDMA") and
            ("parallelDMA" in first or ends[0] < ends[1]) and
            max(a[11], b[7]) < min(ends) <= max(ends) <= min(a[31], b[31]),
            "paired payload interval or order")
    return verify_launch.order(a, b)


def window(folder, *, manifest=None):
    folder = Path(folder).absolute()
    require(folder.suffix == ".pxlive" and folder.resolve(strict=True) == folder, "invalid recording path")
    index = read(folder / "index.json")
    paired = "paired" in index
    items = index.get("paired", [])
    require(type(items) is list and len(items) == int(paired) and
            (manifest is None or identical(index, manifest)), "unexpected membership")
    entries = [index, *items]
    for row in entries:
        receipt(row["receipt"], paired=paired)
    require({v.name for v in folder.iterdir()} == {"index.json", *(v["receipt"]["card"]+".npy" for v in entries)},
            "unexpected folder contents")
    if not paired:
        return array_member(folder, index)
    evidence = joint(index["receipt"], items[0]["receipt"])
    return dict(cards=[array_member(folder, index, primary=True), array_member(folder, items[0])],
                commonStart="PXI_Trig0", **evidence)


def history_bounds(r):
    """An 8-byte group holds four samples in mono or two per input in dual."""
    single = "sampledInput" in r
    return dict(firstSample=r["firstGroup"] * (4 if single else 2),
                samplesPerChannel=r["retainedBytes"] // (2 if single else 4),
                **({"sampledInput": r["sampledInput"]} if single else {}))


def array_member(folder, index, *, primary=False):
    fields = set("format file receipt dtype shape channels nominalTiming verifiedVoltage arraySHA256".split())
    if primary:
        fields.add("paired")
    if "estimatedScale" in index:
        fields.update(("estimatedScale", "tableSHA256"))
    r = index["receipt"]
    card, size = r["card"], r["retainedBytes"]
    ch = r.get("sampledInput")
    divisor = (SINGLE_DIVIDER if ch is not None else DIVIDER)[r["rate"]]
    count = 1 if ch is not None else 2
    bounds = history_bounds(r)
    samples = bounds["samplesPerChannel"]
    labels = [f"Pair02D{divisor}", f"Pair13D{divisor}"]
    name = card + ".npy"
    expected = "PXIe-5160 paired rolling ADC 1" if primary else "PXIe-5160 rolling ADC 1"
    require(set(index) == fields and index["file"] == name and index["format"] == expected and
            index["dtype"] == "<i2" and index["verifiedVoltage"] is False and index["nominalTiming"] is True and
            identical(index["shape"], [samples, count]) and
            index["channels"] == (labels if ch is None else [labels[ch]]), "array metadata")
    if "estimatedScale" in index or "tableSHA256" in index:
        scales = index["estimatedScale"]
        require(re.fullmatch("[0-9a-f]{64}", index["tableSHA256"]) and len(scales) == 2 and
                all(type(s["input"]) is int and s["input"] == i and identical(s["columns"], [i, i+2])
                    and type(s["mvPerCode"]) in (float, int) and 0 < s["mvPerCode"] < 10 and
                    type(s["zeroMV"]) in (float, int) and abs(s["zeroMV"]) < 1000
                    for i, s in enumerate(scales)) and
                identical([v["offsetDAC"] for v in scales], r["centers"]), "level table")
    shape = f"({samples}, {count})"
    desc = "{'descr': '<i2', 'fortran_order': False, 'shape': " + shape + ", }"
    header = b"\x93NUMPY\x01\x00\x76\x00" + desc.encode().ljust(117) + b"\n"
    path = local(folder / name)
    require(path.stat().st_size == 128 + size, "array length")
    h = sha256(header)
    lo, hi = 512, -513
    with path.open("rb") as f:
        require(f.read(128) == header, "unexpected NPY header")
        while block := f.read(1 << 20):
            h.update(block)
            codes = array.array("h", block)
            if sys.byteorder != "little":
                codes.byteswap()
            lo, hi = min(lo, min(codes)), max(hi, max(codes))
    require(-512 <= lo <= hi <= 511 and h.hexdigest() == index["arraySHA256"], "ADC range or digest")
    return dict(card=card, **bounds,
                minCode=lo, maxCode=hi, arraySHA256=h.hexdigest())


def check_start_idle_stop(root, key, request, sw, py, prior):
    """The v300 paired preflight stopped on START before setup or arm.

    Check only the observed terminal state after two successful solo runs.
    An empty result is never a waveform receipt or permission to rearm.
    """
    require(key == "live-000003" and len(prior) == 2 and
            [(item["card"], item["round"], item["rate"]) for item in prior] == [("A", 1, 4), ("B", 1, 4)] and
            identical(request, dict(card="AB", rate=4, capacityMiB=16, durationMS=1000, export=True)),
            "unexpected idle-stop request")
    for suffix in (".pxlive", "-closed.json"):
        target = root / (key + suffix)
        require(not target.is_symlink() and not target.exists(), "unexpected result after preflight stop")
    for scan, prefix in ((sw, "host-"), (py, "")):
        for card in scan["cards"]:
            p = card["probe"]
            require(p["ProbeVersion"] == 300 and p["PCICommand"] == 0 and p["RollingReady"] == 1 and
                    p["RollingRestored"] == p["RollingReturned"] == 1 and p["RollingRetained"] == 0 and
                    p["RollingRound"] == 1 and p["RollingMethod"] == METHOD[4] and p["RollingStop"] > 0,
                    "previous solo state")
            stopped = dict(Method=PAIR[4], Round=2, Frames=0, Bytes=0, Previous=p["RollingStop"], Raw=0,
                           Stop=0, HighWater=0, Clock=0, Ratio=0xffffffff, Stage=1, Failure=5, Issue=0,
                           ErrorAt=0x20a50, ErrorValue=0x3c076, Ready=0, Returned=0, Retained=0, Restored=1)
            p.update({"Rolling" + k: v for k, v in stopped.items()})
        require(identical(scan, read(root / (prefix + key + ".json"))), "unexpected idle-stop status")
    return dict(card="AB", rate=4, stoppedBeforeSetup=True, bytes=0, frames=0, restored=True,
                startStatus=0x3c076, ready=False)


def throughput(records):
    """Unique input bytes divided by the longer card run. Include setup
    and teardown separately as host payload, exclude optional NPY export.
    """
    require(len(records) in (1, 2), "expected one card or a pair")
    first = records[0]
    paired = len(records) == 2
    for record in records:
        receipt(record, paired=paired)
    if paired:
        joint(*records)
    size = sum(r["acquiredBytes"] for r in records)
    elapsed = max(r["elapsedUS"] for r in records)
    nominal = sum(r["nominalBytesPerSecond"] for r in records) / 1e6
    peak = max((r.get("backlog", {}).get("peakBytes", 0) for r in records), default=0)
    return dict(card="AB" if paired else first["card"], round=first["round"],
                secondRound=records[1]["round"] if paired else None, rate=first["rate"],
                elapsedUS=elapsed, elapsedHostUS=first["elapsedHostUS"],
                latestPerCard=[r.get("backlog", {}).get("latestBytes") for r in records],
                framesPerCard=first["frames"], lapsPerCard=first["laps"], uniqueBytes=size,
                retainedPerCard=first["retainedBytes"], **history_bounds(first),
                peakBytes=peak if "backlog" in first else None,
                pressureStop=peak >= 128 << 20 if "backlog" in first else None,
                nominalMBs=round(nominal, 5), payloadMBs=round(size/elapsed, 5),
                hostMBs=round(size/first["elapsedHostUS"], 5), phaseVerified=False)


def audit(root, cards=None, *, version=293, check_arrays=True, summarize=False):
    """Check each stopped run against two readers and the unmodified other card."""
    root = Path(root).absolute()
    require(root.resolve(strict=True) == root and root.is_dir() and version in VERSIONS, "session directory")
    setup = verify(root, version=version)
    require(identical(setup, read(root / "verified-setup.json")) and setup["armed"] is False, "setup")
    sw = read(root / "host-analog-complete.json")
    py = read(root / "analog-complete.json")
    require(identical(sw, read(root / "after-cache.json")) and len(py["cards"]) == len(sw["cards"]) == 2,
            "setup readback")
    ids = [c["registry_id"] for c in py["cards"]]
    for c in sw["cards"]:
        p = c["probe"]
        require(p["PCICommand"] == 0 and p["ProbeVersion"] == version and p["AnalogRangeMV"] == 1000 and
                p["AnalogBandwidthMHz"] == 20 and not any(k.startswith("Rolling") for k in p), "unexpected start")
    runs = sorted(p.name for p in root.glob("live-*-request.json"))
    require(0 < len(runs) <= 131070, "empty run series")
    results = []
    for num, file in enumerate(runs, 1):
        key = f"live-{num:06d}"
        require(file == key + "-request.json", "missing or reordered request")
        request = read(root / file)
        response = root / (key + "-result.json")
        if version == 300 and num == len(runs) == 3 and local(response).stat().st_size == 0:
            results.append(check_start_idle_stop(root, key, request, sw, py, results))
            continue
        result = read(response)
        r = result["receipt"]
        paired = "second" in result
        name = "AB" if paired else r["card"]
        both = [r, result["second"]] if paired else [r]
        for rec in both:
            props = receipt(rec, paired=paired)
            i = "AB".index(rec["card"])
            require(ids[i] == rec["registryID"] and rec["version"] == version, "service changed")
            for scan in (sw, py):
                p = scan["cards"][i]["probe"]
                require(rec["round"] == p.get("RollingRound", 0) + 1 and rec["previousStop"] == p.get("RollingStop", 0),
                        "restart chain")
                p.update({"Rolling" + k: v for k, v in props.items()})
        evidence = joint(*both) if paired else None
        require(identical(request, dict(card=name, rate=r["rate"], capacityMiB=r["capacityBytes"] >> 20,
                                       durationMS=request["durationMS"], export="export" in result)) and
                type(request["durationMS"]) is int and 1 <= request["durationMS"] <= 86400000 and
                any(rec["elapsedUS"] >= request["durationMS"] * 1000 or
                    rec.get("backlog", {}).get("peakBytes", 0) >= 128 << 20 for rec in both) and
                set(result) <= {"receipt", "export", "second"}, "recorded command")
        require(identical(sw, read(root / ("host-" + key + ".json"))) and
                identical(py, read(root / (key + ".json"))), "unexpected post-stop status")
        item = dict(card=r["card"], round=r["round"], rate=r["rate"], bytes=r["acquiredBytes"],
                    retained=r["retainedBytes"], laps=r["laps"], outstanding=r["peakOutstanding"],
                    MBs=round(r["measuredBytesPerSecond"] / 1e6, 5), maxMasterUS=r["maximumMasterUS"])
        if "backlog" in r:
            item.update(r["backlog"], pressureStop=any(rec["backlog"]["peakBytes"] >= 128 << 20 for rec in both))
        if paired:
            item.update(card=name, secondRound=both[1]["round"], secondBacklog=both[1]["backlog"],
                        combinedMBs=round(2*r["acquiredBytes"] / max(v["elapsedUS"] for v in both), 5), **evidence)
        target = root / (key + ".pxlive")
        if request["export"]:
            require(identical(result["export"]["receipt"], r) and "estimatedScale" in result["export"],
                    "export and receipt differ")
            if paired:
                peer = result["export"]["paired"]
                require(len(peer) == 1 and identical(peer[0]["receipt"], both[1]) and
                        "estimatedScale" in peer[0], "second export and receipt differ")
            if check_arrays:
                item.update(window(target, manifest=result["export"]))
        else:
            require(not target.exists() and not target.is_symlink(), "unexpected array")
        if summarize:
            item = throughput(both)
            item.update(durationMS=request["durationMS"], exported=request["export"])
        results.append(item)
    require(cards is None or identical(py["cards"], cards), "final inventory mismatch")
    return results


def from_module(data):
    """Audit one module-live receipt, optionally with its last-page --levels summary.

    A raw receipt has no voltage data. With --levels we can check the input
    identities, range ordering and page length, but cannot recompute voltages
    without the waveform and calibration table.
    """
    require(type(data) is dict, "module receipt")
    levels = "receipt" in data
    r = data["receipt"] if levels else data
    require(type(r) is dict, "module transfer")
    stats = throughput([r])
    channels = [r["sampledInput"]] if "sampledInput" in r else [0, 1]
    if levels:
        require(set(data) == {"receipt", "inputs", "pointsPerInput", "tableSHA256"}
                and type(data["tableSHA256"]) is str and re.fullmatch(r"[0-9a-f]{64}", data["tableSHA256"])
                and type(data["inputs"]) is list and len(data["inputs"]) == len(channels), "module levels")
        # Last 262,144 DMA groups, with four words per group.
        points = min(stats["samplesPerChannel"], 1048576 // len(channels))
        require(type(data["pointsPerInput"]) is int and data["pointsPerInput"] == points, "level page length")
        for expected, row in zip(channels, data["inputs"]):
            require(type(row) is dict and set(row) == {"input", "minMV", "meanMV", "maxMV"}
                    and type(row["input"]) is int and row["input"] == expected, "level input")
            values = [row[k] for k in ("minMV", "meanMV", "maxMV")]
            require(all(type(v) in (int, float) and -math.inf < v < math.inf for v in values)
                    and values[0] <= values[1] <= values[2], "level range")
        stats["levelPagePointsPerInput"] = points
    return dict(stats, registryID=r["registryID"], inputs=channels,
                nominalMSps=1000 / r["sampleIntervalNS"],
                historySeconds=stats["samplesPerChannel"] * r["sampleIntervalNS"] / 1e9)


def from_group(rows):
    """Two receipt-only RAM rings, without writing or reopening a waveform."""
    require(type(rows) is list and len(rows) == 2, "two group receipts")
    for r in rows:
        receipt(r, paired=True)
    joint(*rows)
    a, b = rows
    require(a["registryID"] != b["registryID"], "duplicate member")
    return dict(ratePerModule=a["rate"], windows=a["frames"], turns=a["laps"],
                acquiredBytes=2*a["acquiredBytes"], historyBytes=2*a["retainedBytes"],
                durationUS=max(r["elapsedUS"] for r in rows), hostUS=a["elapsedHostUS"],
                payloadMBs=round(2*a["acquiredBytes"]/max(r["elapsedUS"] for r in rows), 4),
                masterPeakUS=[r["maximumMasterUS"] for r in rows],
                backlogPeakBytes=[r["backlog"]["peakBytes"] for r in rows if "backlog" in r],
                parallelDMA=a.get("parallelDMA"), restored=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("path", type=Path)
    parser.add_argument("--series", action="store_true", help="verify a full offline bench archive")
    parser.add_argument("--version", type=int, choices=VERSIONS, default=VERSIONS[-1])
    parser.add_argument("--throughput", action="store_true", help="summarize verified hardware runs in decimal MB/s")
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--group", action="store_true", help="audit group-live JSON without waveform data")
    source.add_argument("--module", action="store_true", help="audit module-live JSON with or without --levels")
    args = parser.parse_args()
    if args.module:
        if args.series or args.throughput:
            parser.error("Use --module alone with a single module-live JSON file")
        result = from_module(read(args.path))
    elif args.group:
        result = from_group(read(args.path))
    elif args.throughput:
        result = dict(version=args.version, runs=audit(args.path, version=args.version, summarize=True))
    else:
        result = audit(args.path, version=args.version) if args.series else window(args.path)
    print(json.dumps(result, indent=2, allow_nan=False))


if __name__ == "__main__":
    main()
