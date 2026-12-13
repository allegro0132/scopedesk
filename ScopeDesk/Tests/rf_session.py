"""Offline stdio tests for RF reports, DDC handles and indexed I/Q or symbol pages."""
from copy import deepcopy
import hashlib
import json
import math
from pathlib import Path
import struct
import sys
import tempfile

sys.dont_write_bytecode = True
from mcp_session import Client


DIGITAL = ("bpsk", "qpsk", "psk8", "qam16", "qam64", "qam256")


def close(actual, expected, tolerance=1e-9):
    assert math.isclose(actual, expected, rel_tol=1e-10, abs_tol=tolerance), (actual, expected)


def suggested(c, source, name, **changes):
    hint = source["analysis"]
    assert hint["name"] == "scope_" + name and hint["arguments"]["frameId"] == source["frameId"]
    return c.call(name, **dict(hint["arguments"], **changes))


def discovery(c):
    catalog = {tool["name"]: tool["inputSchema"] for tool in c.rpc("tools/list")["tools"]}
    assert set(catalog["scope_open"]["properties"]["rf"]["enum"]) == {"multitone", "iq", "qamIF", *DIGITAL}
    props = catalog["scope_rf"]["properties"]
    assert props["holdFrameIds"] == dict(type="array", minItems=1, maxItems=7, uniqueItems=True,
                                         items=dict(type="string", minLength=1, maxLength=32))
    assert "trend" in props["fields"]["items"]["enum"]
    assert props["firstSegment"] == dict(type="integer", minimum=0, maximum=999_992)
    assert props["segmentCount"] == dict(type="integer", minimum=1, maximum=4096)
    for tool in ("rf", "ddc", "iq", "vsa"):
        schema = catalog["scope_" + tool]
        assert ("quadrature" in schema["required"]) == (tool in {"iq", "vsa"})
        assert schema["additionalProperties"] is False and "fields" in schema["properties"]
    for bad in [dict(protocol="spi"), dict(shape="sine"), dict(noiseV=-1), dict(seed=True),
                dict(rateHz=1e6), dict(noiseV=101), dict(first=1 << 52)]:
        c.call("open", source="demo", rf="iq", error=True, **bad)
    c.call("open", source="demo", rf="other", error=True)
    opts = dict(source="demo", rf="qamIF", noiseV=.05, seed=27)
    a = c.call("open", **opts, first=333, count=512)
    b = c.call("open", **opts, first=401, count=111)
    raw = c.call("samples", frameId=a["frameId"], mode="raw", first=68, count=111)["samples"]
    assert raw == c.call("samples", frameId=b["frameId"], mode="raw")["samples"]
    assert a["sourceFirst"] == 333 and b["sourceFirst"] == 401
    tiny = c.call("open", source="demo", rf="multitone", count=10)
    assert "rf" not in tiny and "analysis" not in tiny


def spectrum(c):
    src = c.call("open", source="demo", rf="multitone", noiseV=0, first=73)
    selected = src["rf"]
    assert selected == src["analysis"]["arguments"]
    whole = suggested(c, src, "rf")
    assert {"traces", "waterfall", "trend"}.isdisjoint(whole) and c.last_bytes < 10_000
    r = whole["rf"]
    assert r["binCount"] == 2049 and r["peak"]["bin"] == 1024 and r["segmentCount"] == 79
    assert r["trend"]["count"] == 79 and "power" not in r["trend"]
    close(r["trend"]["mean"], r["band"]["power"])
    close(r["binHz"], 4e6 / 4096)
    close(r["rbwHz"], r["binHz"] * 1.5)
    close(r["channel"]["lowerDBc"], -20, .001)
    close(r["channel"]["upperDBc"], -30, .001)
    close(r["channel"]["main"]["dBm"], 10 * math.log10(2.5), .001)
    reduced = c.call("rf", **selected, fields=["peak"])
    assert set(reduced["rf"]) == {"peak", "warnings"} and reduced["rf"]["peak"] == r["peak"]
    assert c.last_bytes < 1300
    names = ["meanPower", "psd", "maxPower", "minPower", "maxPSD", "minPSD"]
    columns = {k: [] for k in names}
    start = 0
    while True:
        page = c.call("rf", **selected, firstBin=start, binCount=4096, traces=names, fields=["binHz"])
        assert page["firstBin"] == start and page["totalBins"] == 2049
        assert len(names) * page["binCount"] <= 4096 and c.last_bytes < 200_000
        close(page["firstHz"], start * r["binHz"])
        for key in names:
            assert len(page["traces"][key]) == page["binCount"]
            columns[key].extend(page["traces"][key])
        if "nextBin" not in page:
            break
        start = page["nextBin"]
    assert len(columns["meanPower"]) == r["binCount"]
    close(sum(columns["meanPower"]), r["totalPower"])
    for p, density, hi, lo, high_density, low_density in zip(*(columns[k] for k in names)):
        assert lo <= p <= hi
        for level, psd in [(p, density), (hi, high_density), (lo, low_density)]:
            close(psd * r["binHz"], level, 1e-20)
    matrix = c.call("rf", **selected, first=29, rowCount=512, fields=["waterfall"])["waterfall"]
    assert matrix["rowCount"] == matrix["nextRow"] == 8 and matrix["columnCount"] == 512
    assert matrix["sampleRanges"][0] == [29, 4096] and matrix["sampleRanges"][1] == [2077, 4096]
    assert len(matrix["power"]) == 4096 and matrix["aggregation"] == "maximum"
    tile = c.call("rf", **selected, first=29, rowCount=3, firstRow=2, firstColumn=5, columnCount=9)["waterfall"]
    assert tile["nextColumn"] == 14 and tile["nextRow"] == 5
    for row in range(3):
        base = (row + 2) * 512 + 5
        assert tile["power"][row*9:(row+1)*9] == matrix["power"][base:base+9]
    args = dict(selected, first=17, count=20000, waterfallRows=3, waterfallColumns=7)
    grid = c.call("rf", **args, rowCount=3)["waterfall"]
    assert grid["sampleRanges"] == [[17, 6144], [4113, 8192], [10257, 8192]]
    frames = []
    for n in range(2):
        single = c.call("rf", **selected, first=17+n*2048, count=4096, binCount=2049)
        frames.append(single["traces"]["meanPower"])
    for col in range(7):
        lo, hi = col * 2049 // 7, (col + 1) * 2049 // 7
        close(grid["power"][col], max(max(a[lo:hi]) for a in frames), 1e-20)
    for changes in [dict(firstBin=1), dict(traces=["meanPower"]), dict(firstColumn=1),
                    dict(binCount=3, traces=["psd", "psd"]), dict(binCount=2, firstBin=2049),
                    dict(rowCount=1, waterfallRows=0), dict(rowCount=1, firstRow=79), dict(rowCount=1, firstColumn=512),
                    dict(fftSize=143), dict(rbwHz=0), dict(overlap=.99), dict(fullScale=-1), dict(removeDC=1),
                    dict(occupiedPercent=100), dict(channelSpacingHz=1), dict(impedanceOhms=0), dict(fields=["wrong"])]:
        c.call("rf", error=True, **dict(selected, **changes))
    changed = c.call("rf", **dict(selected, rbwHz=1000, overlap=.25, fullScale=.1, lowHz=850000,
                                   highHz=900000, occupiedPercent=90))["rf"]
    assert changed["fftSize"] == 8192 and changed["peak"]["frequencyHz"] == 875000
    assert changed["clippedSamples"] > 0 and changed["occupied"]["percent"] == 90
    assert c.call("rf", **selected)["rf"] == r


def trend(c):
    # The 2 V pulse occupies the first 16 of each 64 samples. At DC only,
    # a half-filled segment has 1 V², while a full-band sum yields 2 V².
    src = c.call("open", source="demo", shape="pulse", first=53, count=100, rateHz=1e6,
                 frequencyHz=15625, amplitudeV=2, duty=.25)
    args = dict(frameId=src["frameId"], channel="A0", first=11, count=83, fftSize=16,
                overlap=.5, window="rectangular", lowHz=0, highHz=0)
    compact = c.call("rf", **args, fields=["trend"])
    assert set(compact["rf"]) == {"trend", "warnings"} and "trend" not in compact and c.last_bytes < 1500
    t = compact["rf"]["trend"]
    assert t["count"] == 9 and t["first"] == t["last"] == t["maximum"] == 4
    assert t["minimum"] == 0 and t["lowIndex"] == 2 and t["highIndex"] == 0
    close(t["mean"], 10 / 9)
    close(t["paprDB"], 10 * math.log10(3.6))
    power = []
    cursor = {}
    while True:
        reply = c.call("rf", **args, **cursor, binCount=3, rowCount=1, fields=["band"], segmentCount=4)
        assert "trend" not in reply["rf"] and reply["binCount"] == 3 and reply["waterfall"]["rowCount"] == 1
        close(reply["rf"]["band"]["power"], t["mean"])
        p = reply["trend"]
        assert p["firstSegment"] == len(power) and p["totalSegments"] == 9
        assert p["segmentCount"] == len(p["power"]) == min(4, 9 - len(power))
        assert p["fftSize"] == 16 and p["hopSamples"] == 8
        assert p["firstSample"] == 11 + len(power) * 8
        close(p["firstTimeS"], (len(power) * 8 + 7.5) / 1e6, 1e-18)
        close(p["stepS"], 8e-6, 1e-18)
        power.extend(p["power"])
        if "nextSegment" not in p:
            break
        assert p["nextSegment"] == len(power)
        cursor = dict(firstSegment=p["nextSegment"])
    assert power == [4, 1, 0, 0, 0, 0, 0, 1, 4]
    full = c.call("rf", **dict(args, highHz=500000, waterfallRows=0, firstSegment=1, segmentCount=4096))
    assert "nextSegment" not in full["trend"] and full["trend"]["segmentCount"] == 8
    close(full["trend"]["power"][0], 2)
    assert full["rf"]["trend"]["mean"] > t["mean"]
    short = c.call("rf", **dict(args, fftSize=4096, first=27, count=19, overlap=0), segmentCount=4096)
    assert "paprDB" not in short["rf"]["trend"]
    p = short["trend"]
    assert p["power"] == [0] and p["totalSegments"] == p["segmentCount"] == 1 and "nextSegment" not in p
    assert p["firstSample"] == 27 and p["fftSize"] == p["hopSamples"] == 16
    close(p["firstTimeS"], 7.5e-6, 1e-18)
    for bad in [dict(firstSegment=0), dict(firstSegment=3, rowCount=1, binCount=1),
                dict(segmentCount=1, firstSegment=-1), dict(segmentCount=1, firstSegment=9),
                dict(segmentCount=1, firstSegment=False), dict(segmentCount=1, firstSegment=1.5),
                dict(segmentCount=0), dict(segmentCount=True), dict(segmentCount=4097),
                dict(segmentCount=1, count=15)]:
        c.call("rf", error=True, **dict(args, **bad))


def hold(c):
    # Different origins, phases and lengths. Seven complete 32-sample FFTs
    # contribute, with no FFT formed across a boundary between acquisitions.
    ids = [c.call("open", source="demo", first=start, count=n, frequencyHz=hz,
                  amplitudeV=amp, phaseDeg=phase)["frameId"]
           for start, n, hz, amp, phase in [(0, 71, 62500, 1, 0), (9001, 135, 62500, 3, 73), (51, 39, 125000, 6, 90)]]
    settings = dict(channel="A0", first=7, fftSize=32, overlap=0, window="rectangular",
                    lowHz=31250, highHz=93750, impedanceOhms=50)
    columns = ["meanPower", "minPower", "maxPower", "psd", "minPSD", "maxPSD"]
    args = dict(settings, frameId=ids[0], holdFrameIds=ids[1:])
    compact = c.call("rf", **args, fields=["band"])
    summary = compact["hold"]
    assert "traces" not in summary and c.last_bytes < 1800
    assert summary["frameIds"] == ids and summary["frames"] == 3 and summary["segments"] == 7
    assert summary["segmentsPerFrame"] == [2, 4, 1]
    assert summary["peakBin"] == 2 and summary["peakHz"] == 62500
    close(summary["peakPower"], 4.5)
    close(summary["peakDBm"], 10 * math.log10(90))
    # Auxiliaries may have fewer rows and segments than the primary. Only
    # the primary should page those arrays or validate their page offsets.
    main_page = dict(firstRow=1, rowCount=1, firstSegment=1, segmentCount=1, binCount=17, traces=columns)
    joined = c.call("rf", **args, **main_page)
    held = joined.pop("hold")
    assert joined == c.call("rf", **settings, frameId=ids[0], **main_page)
    one = [c.call("rf", **settings, frameId=k, binCount=17, traces=columns, rowCount=1) for k in ids]
    for block in one:
        assert block["waterfall"]["rows"] > 0 and "hold" not in block
    for name in columns:
        for j, value in enumerate(held["traces"][name]):
            points = [report["traces"][name][j] for report in one]
            expected = sum(p * n for p, n in zip(points, [2, 4, 1])) / 7
            if name.startswith("max"):
                expected = max(points)
            if name.startswith("min"):
                expected = min(points)
            close(value, expected, 1e-18)
    close(held["traces"]["maxPower"][4], 18)  # Stronger out-of-band tone.
    small = c.call("rf", **args, count=32, firstBin=2, binCount=1)
    assert small["hold"]["segmentsPerFrame"] == [1, 1, 1] and small["nextBin"] == 3
    assert list(small["hold"]["traces"]) == ["meanPower"]
    close(small["hold"]["traces"]["meanPower"][0], 5/3)
    end = c.call("rf", **dict(args, holdFrameIds=ids[:0:-1]), firstBin=small["nextBin"], binCount=4096)
    assert end["hold"]["frameIds"] == [ids[0], ids[2], ids[1]] and "nextBin" not in end
    assert len(end["hold"]["traces"]["meanPower"]) == 14
    assert c.call("rf", **args, fields=["band"]) == compact
    for bad in [[], ids[1], [None], [False], [3], [""], ["z" * 33], ["f0"], [ids[0]],
                [ids[1], ids[1]], ids[1:] + [ids[0]], [f"id{i}" for i in range(8)]]:
        c.call("rf", **dict(args, holdFrameIds=bad), error=True)
    c.call("rf", **args, count=33, error=True)
    for changes in [dict(count=22), dict(count=31), dict(rateHz=2e6), dict(rf="iq")]:
        other = c.call("open", source="demo", **changes)["frameId"]
        c.call("rf", **dict(args, holdFrameIds=[other]), error=True)
        c.call("close", frameId=other)
    c.call("close", frameId=ids[1])
    c.call("rf", **args, error=True)
    # A failed request must not leak a partial aggregate into a single page.
    assert c.call("rf", **settings, frameId=ids[0], **main_page) == joined
    only_a0 = c.call("open", source="demo", rf="multitone", count=8192)
    pair = c.call("open", source="demo", rateHz=4e6, count=8192)
    c.call("rf", frameId=pair["frameId"], channel="A0", quadrature="A1",
           holdFrameIds=[only_a0["frameId"]], error=True)

    # Different asynchronous signal sources on the same complex grid.
    src = c.call("open", source="demo", rf="iq", first=133, count=8192)
    extra = c.call("open", source="demo", rf="qpsk", first=7, count=16384)
    opts = dict(src["rf"], holdFrameIds=[extra["frameId"]], binCount=4096, traces=columns)
    whole = c.call("rf", **opts)
    assert whole["rf"]["isComplex"] and whole["hold"]["segmentsPerFrame"] == [3, 7]
    assert "peakDBm" not in whole["hold"] and whole["nextBin"] == 4096 // len(columns)
    assert sum(map(len, whole["hold"]["traces"].values())) <= 4096
    assert c.last_bytes < 300_000
    part = c.call("rf", **opts, firstBin=whole["nextBin"])
    assert part["firstBin"] == whole["nextBin"] and part["hold"]["peakHz"] == whole["hold"]["peakHz"]
    c.call("iq", frameId=src["frameId"], channel="I", quadrature="Q", holdFrameIds=[extra["frameId"]], error=True)

    # All eight slots can participate. A closed or evicted ID cannot be
    # resolved from a cached report, even when the numeric inputs match.
    zeros = [c.call("open", source="demo", count=64, shape="dc")["frameId"] for _ in range(8)]
    opts = dict(frameId=zeros[0], channel="A0", holdFrameIds=zeros[1:])
    silent = c.call("rf", **opts)["hold"]
    assert silent == dict(frameIds=zeros, frames=8, segments=8, segmentsPerFrame=[1]*8)
    ninth = c.call("open", source="demo", count=64, shape="dc")
    assert ninth["evicted"] == [zeros[1]]
    c.call("rf", **opts, error=True)
    assert "hold" not in c.call("rf", frameId=zeros[0], channel="A0")


def iq(c):
    src = c.call("open", source="demo", rf="iq", first=337, count=8000)
    full = suggested(c, src, "iq")
    assert full["total"] == 8000 and "points" not in full
    a = full["iq"]
    close(a["iDC"], .035, 1e-5)
    close(a["qDC"], -.018, 1e-5)
    assert 124900 < a["meanFrequencyHz"] < 125100 and len(a["ccdf"]) == 13
    first = suggested(c, src, "iq", first=31, count=41, limit=13)
    second = suggested(c, src, "iq", first=31, count=41, offset=first["next"], limit=30)
    assert second["iq"] == first["iq"] and "next" not in second and second["total"] == 41
    assert first["points"][0][0] == 31 and first["points"][0][-1] is None
    assert second["points"][0][0] == 44 and second["points"][0][-1] is not None
    point = suggested(c, src, "iq", first=31, count=41, offset=13, limit=1, conjugate=True,
                      columns=["sourceSample", "timeS", "sample", "q", "frequencyHz"], fields=["envelopePeak"])
    p = point["points"][0]
    assert p[0] == 337 + 44 and p[2] == 44 and "ccdf" not in point["iq"]
    close(p[1], 381e-6)
    close(p[3], -second["points"][0][2])
    close(p[4], -second["points"][0][-1])
    gated = suggested(c, src, "iq", phaseFloorDB=0, limit=2, columns=["phaseDeg", "frequencyHz"])
    assert gated["points"] == [[None, None]] * 2 and gated["iq"]["validPhaseCount"] == 0
    for changes in [dict(quadrature="I"), dict(quadrature="missing"), dict(conjugate=1), dict(phaseFloorDB=1),
                    dict(columns=["phaseDeg"]), dict(limit=1, offset=8001), dict(limit=1, columns=["decision"])]:
        c.call("iq", error=True, **dict(src["analysis"]["arguments"], **changes))
    for name in ["iq", "vsa"]:
        c.call(name, error=True, frameId=src["frameId"], channel="I")


def symbols(c):
    for modulation in DIGITAL:
        src = c.call("open", source="demo", rf=modulation, first=97)
        base = suggested(c, src, "vsa", first=21, count=30000)
        v = base["vsa"]
        assert "symbols" not in base and v["reliable"] and v["settings"]["modulation"] == modulation
        assert base["total"] == v["symbolCount"] and v["symbolCount"] >= 2999
        assert abs(v["frequencyOffsetHz"] - 420) < 1 and v["evmRMSPercent"] < 2
        assert c.last_bytes < 8000
        for name, value, field in [("peakEVM", "evmPercent", "evmPeakPercent"),
                                   ("peakMagnitudeError", "magnitudeErrorPercent", "magnitudeErrorPeakPercent"),
                                   ("peakPhaseError", "phaseErrorDeg", "phaseErrorPeakDeg")]:
            peak = v[name]
            close(abs(peak[value]), v[field])
            page = suggested(c, src, "vsa", first=21, count=30000, offset=peak["index"], limit=1,
                             fields=[name], columns=["index", "sample", "sourceSample", "timeS", value])
            assert set(page["vsa"]) == {name, "warnings", "reliable"}
            assert page["symbols"][0] == [peak[k] for k in page["order"]]
            close(peak["sample"] + 97, peak["sourceSample"])
            close(peak["sourceSample"] / 1e6, peak["timeS"])
        start = suggested(c, src, "vsa", maxSymbols=32, limit=29)
        end = suggested(c, src, "vsa", maxSymbols=32, offset=start["next"], limit=32)
        assert end["total"] == 32 and len(end["symbols"]) == 3 and "next" not in end
        assert start["order"] == end["order"] and end["symbols"][-1][0] == 31
    args = src["analysis"]["arguments"]
    silent = c.call("vsa", **args, count=10, limit=1)
    assert not silent["vsa"]["reliable"] and silent["symbols"] == [] and silent["total"] == 0
    assert "peakEVM" not in silent["vsa"] and silent["vsa"]["warnings"]
    for changes in [dict(modulation="qam4"), dict(symbolRateHz=900000), dict(gain=0), dict(maxSymbols=15),
                    dict(rrcSpan=5), dict(rrcRollOff=1.5), dict(frequencyOffsetHz=-500000),
                    dict(timingOffsetSamples=11), dict(quadrature="I"), dict(limit=300), dict(offset=0),
                    dict(limit=1, columns=["i", "i"]), dict(fields=["symbols"])]:
        c.call("vsa", error=True, **dict(args, **changes))


def conversion(c):
    src = c.call("open", source="demo", rf="qamIF", first=143, count=50000)
    args = src["analysis"]["arguments"]
    assert args["bandwidthHz"] == 300000 and args["centerHz"] == 1e6
    for changes in [dict(centerHz=0), dict(decimation=0), dict(decimation=65537), dict(quadrature="A0"),
                    dict(centerHz=2e6), dict(bandwidthHz=1e6), dict(count=12), dict(fields=["gain"])]:
        c.call("ddc", error=True, **dict(args, **changes))
    child = suggested(c, src, "ddc", first=51, count=40791)
    assert child["channels"] == ["I", "Q"] and child["frameId"] != src["frameId"]
    assert child["parentFrameId"] == src["frameId"] and child["parentFirst"] == 51 and child["parentCount"] == 40791
    d = child["ddc"]
    mapping = child["sourceMap"]
    assert d["outputRateHz"] == 1e6 and child["centerHz"] == d["centerHz"] == 1e6
    assert d["sourceFirst"] == 143 + d["inputFirst"] == 4 * child["sourceFirst"]
    assert d["inputFirst"] == 51 + d["trimLeft"] and d["sourceStride"] == d["inputStride"] == 4
    assert d["sourceDelaySamples"] == d["delaySamples"] == (d["filterTaps"] - 1) // 2
    assert d["trimLeft"] + (child["count"] - 1) * 4 + 1 + d["trimRight"] == child["parentCount"]
    close(child["startS"], d["sourceFirst"] / 4e6)
    for key in ["sourceFirst", "sourceStride", "sourceDelaySamples", "inputFirst", "inputStride"]:
        assert mapping[key] == d[key]
    report = suggested(c, child, "vsa")
    assert report["sourceMap"] == mapping and report["centerHz"] == 1e6
    v = report["vsa"]
    assert v["settings"]["rrcRollOff"] == .35 and v["settings"]["modulation"] == "qam16"
    assert v["reliable"] and v["evmRMSPercent"] < 2 and v["matchedFilterTaps"] == 121
    peak = v["peakEVM"]
    close(peak["sourceSample"], peak["parentSample"] + 143)
    close(peak["parentSample"], d["inputFirst"] + 4 * peak["sample"])
    close(peak["timeS"], peak["sourceSample"] / 4e6)
    iq_args = dict(frameId=child["frameId"], channel="I", quadrature="Q")
    delayed = suggested(c, src, "ddc", first=2048, count=40000)
    phase = suggested(c, src, "ddc", phaseDegrees=90)
    held = c.call("rf", **iq_args, fftSize=512, holdFrameIds=[delayed["frameId"]], binCount=4)
    assert held["sourceMap"] == mapping and held["hold"]["frames"] == 2
    c.call("rf", **iq_args, fftSize=512, holdFrameIds=[delayed["frameId"], phase["frameId"]], error=True)
    span = c.call("rf", **iq_args, first=113, fftSize=512, rowCount=2, firstSegment=1, segmentCount=1)
    assert span["sourceMap"] == mapping and span["waterfall"]["sampleRanges"] == [[113, 512], [369, 512]]
    assert span["trend"]["firstSample"] == 369
    close(span["trend"]["firstTimeS"], 511.5e-6)
    segment = c.call("rf", **iq_args, first=369, count=512, fftSize=512)
    close(span["trend"]["power"][0], segment["rf"]["band"]["power"])
    iq_page = c.call("iq", **iq_args, first=73, offset=21, limit=1, columns=["sample", "parentSample", "sourceSample"])
    assert iq_page["points"] == [[94, d["inputFirst"] + 94 * 4, d["sourceFirst"] + 94 * 4]]
    next_frame = c.call("ddc", **iq_args, first=37, decimation=2, centerHz=10000, bandwidthHz=110000,
                        fields=["filterTaps", "delaySamples"])
    assert set(next_frame["ddc"]) == {"filterTaps", "delaySamples"}
    later = next_frame["sourceMap"]
    assert next_frame["centerHz"] == 1_010_000 and later["sourceStride"] == 8
    assert later["sourceFirst"] == mapping["sourceFirst"] + later["inputFirst"] * 4
    assert later["sourceDelaySamples"] == d["delaySamples"] + next_frame["ddc"]["delaySamples"] * 4
    assert later["parentFrameId"] == child["frameId"]
    c.call("close", frameId=child["frameId"])
    c.call("close", frameId=src["frameId"])
    assert suggested(c, next_frame, "rf")["rf"]["isComplex"]
    c.call("vsa", **child["analysis"]["arguments"], error=True)
    c.call("ddc", frameId=next_frame["frameId"], channel="I", quadrature="Q", centerHz=60000, error=True)


def write_snapshot(path, header, columns):
    # Recompute the digest even for bad metadata so the mapping validation
    # is exercised independently of snapshot integrity checks.
    data = json.dumps(header, ensure_ascii=False, separators=(",", ":")).encode()
    body = b"SDSCOPE1" + struct.pack("<Q", len(data)) + data
    for name in header["channels"]:
        body += struct.pack(f"<{header['count']}d", *columns[name])
    path.write_bytes(body + hashlib.sha256(body).digest())


def math_projection(c, root):
    source = c.call("open", source="demo", rf="qamIF", count=8192)
    base = suggested(c, source, "ddc")
    assert base["sourceMap"]["sourceFirst"] == 40
    m = c.call("math", frameId=base["frameId"], channel="I", op="invert", first=10)
    link = m["sourceMap"]
    assert m["channels"] == ["M"] and m["sourceFirst"] == 20 and m["parentFirst"] == 10
    assert link["sourceFirst"] == 80 and link["sourceStride"] == 4 and link["sourceDelaySamples"] == 39
    assert link["inputFirst"] == 10 and link["inputStride"] == 1 and link["parentFrameId"] == base["frameId"]
    assert c.call("rf", frameId=m["frameId"], channel="M", first=7)["sourceMap"] == link
    details = m["metadata"]["details"]
    assert details["ddcProjection"] == "real" and details["inputFormat"] == "ddc"
    assert not ({"totalPhaseDegrees", "phaseDegrees", "bandwidthHz", "filterTaps", "mixerGain"} & set(details))
    query = dict(channel="M", centerHz=50000, bandwidthHz=20000, decimation=2)
    c.call("ddc", frameId=m["frameId"], channel="M", error=True)
    next_frame = c.call("ddc", frameId=m["frameId"], **query)
    s = next_frame["sourceMap"]
    assert s["inputFirst"] == 84 and s["sourceFirst"] == 416 and s["sourceStride"] == 8
    assert s["sourceDelaySamples"] == 375 and next_frame["centerHz"] == 1050000
    assert next_frame["metadata"]["details"]["phaseReference"] == "realProjection"
    phased = suggested(c, source, "ddc", phaseDegrees=31)
    combined = c.call("math", frameId=phased["frameId"], channel="Q", op="add", other="I",
                      otherFrameId=base["frameId"], first=13, otherFirst=700, count=512)
    assert combined["sourceMap"]["sourceFirst"] == 40 + 13 * 4
    absolute = c.call("math", frameId=combined["frameId"], channel="M", op="absolute", first=5)
    assert absolute["sourceMap"]["sourceFirst"] == 40 + 18 * 4
    restarted = c.call("ddc", frameId=absolute["frameId"], channel="M", centerHz=210000,
                       bandwidthHz=50000, phaseDegrees=-13)
    assert float(restarted["metadata"]["details"]["totalPhaseDegrees"]) == -13
    assert restarted["sourceMap"]["sourceStride"] == 4

    def capture(frame, file):
        header = {k: frame[k] for k in ("channels", "count", "unit", "intervalS", "startS", "source", "metadata")}
        header.update(first=frame["sourceFirst"], publishedAt=1.0)
        values = c.call("samples", frameId=frame["frameId"], mode="raw")["samples"]
        write_snapshot(root / file, header, values)
        return header, values

    capture(base, "base.scope")
    header, values = capture(m, "real.scope")
    for file, start, stride in [("base.scope", 40, 4), ("real.scope", 80, 1)]:
        page = c.call("open", source="file", file=file, first=7, count=1024)
        assert page["sourceMap"]["sourceFirst"] == start + 7 * 4
        assert "parentFrameId" not in page["sourceMap"]
        fields = page["metadata"]["details"]
        assert int(fields["inputFirst"]) == (40 if stride == 4 else 10) + 7 * stride
        assert int(fields["sourceFirst"]) == page["sourceMap"]["sourceFirst"]
        again = c.call("math", frameId=page["frameId"], channel=page["channels"][0], op="invert", first=9)
        assert again["sourceMap"]["sourceFirst"] == start + 16 * 4
        derived = c.call("ddc", frameId=again["frameId"], **query)
        assert derived["sourceMap"]["sourceFirst"] == start + 16 * 4 + derived["ddc"]["inputFirst"] * 4

    # Older real projections retained the previous DDC fields unshifted.
    old = deepcopy(header)
    old["metadata"]["details"] = dict(base["metadata"]["details"], inputFormat="ddc", operation="invert", channel="I")
    write_snapshot(root / "legacy.scope", old, values)
    legacy = c.call("open", source="file", file="legacy.scope")
    assert legacy["sourceMap"]["sourceFirst"] == 80
    assert c.call("ddc", frameId=legacy["frameId"], **query)["sourceMap"]["sourceFirst"] == 416

    # A large epoch makes a one-sample shift in Double visibly inaccurate.
    # Two inversions on shifted selections must reproduce a direct mix.
    epoch = deepcopy(header)
    epoch["startS"] = 2 ** 32
    epoch["metadata"].pop("startCorrection", None)
    write_snapshot(root / "epoch.scope", epoch, values)
    original = c.call("open", source="file", file="epoch.scope")
    a = c.call("math", frameId=original["frameId"], channel="M", op="invert", first=7)
    b = c.call("math", frameId=a["frameId"], channel="M", op="invert", first=12, count=1024)
    assert abs(b["metadata"]["startCorrection"]["residualS"]) > 1e-9
    tune = dict(channel="M", centerHz=125000, bandwidthHz=100000, decimation=2)
    direct = c.call("ddc", frameId=original["frameId"], first=19, count=1024, **tune)
    repeated = c.call("ddc", frameId=b["frameId"], **tune)
    assert direct["sourceMap"]["sourceFirst"] == repeated["sourceMap"]["sourceFirst"]
    x, y = [c.call("samples", frameId=h["frameId"], mode="raw")["samples"] for h in [direct, repeated]]
    for name in ("I", "Q"):
        assert len(x[name]) == len(y[name]) and max(abs(i-j) for i, j in zip(x[name], y[name])) < 2e-10

    for key, bad in [("sourceStride", "0"), ("sourceStride", str(2**63-1)), ("sourceDelaySamples", "-1"),
                     ("sourceDelaySamples", "81"), ("sourceFirst", "79"), ("inputFirst", str(2**63-1)),
                     ("inputStride", "2"), ("rangeCount", "0"), ("sourceIntervalS", "nan"),
                     ("sourceIntervalS", "1"), ("ddcProjection", "iq")]:
        broken = deepcopy(header)
        broken["metadata"]["details"][key] = bad
        write_snapshot(root / "broken.scope", broken, values)
        c.call("open", source="file", file="broken.scope", error=True)
        c.call("open", source="file", file="broken.scope", first=3, count=101, error=True)


def sigmf():
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder)
        points = b"".join(struct.pack("<ff", math.cos(j * math.tau / 16), math.sin(j * math.tau / 16))
                          for j in range(4096))
        for name, timed in [("timed", True), ("noClock", False)]:
            g = {"core:version": "1.2.0", "core:datatype": "cf32_le", "core:offset": 123}
            if timed:
                g["core:sample_rate"] = 1_000_000
            header = {"global": g, "captures": [{"core:sample_start": 123, "core:frequency": 96e6}], "annotations": []}
            (root / (name + ".sigmf-meta")).write_text(json.dumps(header))
            (root / (name + ".sigmf-data")).write_bytes(points)
        c = Client("--root", root)
        try:
            assert set(c.call("list")["files"]) == {"timed.sigmf-meta", "noClock.sigmf-meta"}
            timed = c.call("open", source="file", file="timed.sigmf-meta", first=29)
            args = dict(frameId=timed["frameId"], channel="I", quadrature="Q")
            assert timed["unit"] == "FS" and timed["sourceFirst"] == 152 and timed["centerHz"] == 96e6
            f = c.call("rf", **args)
            assert f["centerHz"] == 96e6 and f["rf"]["peak"]["frequencyHz"] == 62500
            c.call("rf", **args, impedanceOhms=50, error=True)
            name = "timed.sigmf-meta"
            other = c.call("open", source="file", file=name, first=700)
            held = c.call("rf", **args, fftSize=1024, holdFrameIds=[other["frameId"]])
            assert held["centerHz"] == 96e6 and held["hold"]["peakHz"] == 62500
            # Existing handles remain immutable when the same file is retuned.
            retuned = json.loads((root / name).read_text())
            retuned["captures"][0]["core:frequency"] = 97e6
            (root / name).write_text(json.dumps(retuned))
            changed = c.call("open", source="file", file=name, first=700)
            c.call("rf", **args, fftSize=1024, holdFrameIds=[changed["frameId"]], error=True)
            assert c.call("rf", **args, fftSize=1024, holdFrameIds=[other["frameId"]]) == held
            derived = c.call("ddc", **args, decimation=2, centerHz=62500, bandwidthHz=200000)
            assert derived["centerHz"] == 96062500
            mirrored = suggested(c, derived, "rf")
            assert mirrored["rf"]["peak"]["frequencyHz"] == 0
            unknown = c.call("open", source="file", file="noClock.sigmf-meta")
            c.call("rf", **args, fftSize=1024, holdFrameIds=[unknown["frameId"]], error=True)
            args["frameId"] = unknown["frameId"]
            u = c.call("iq", **args, offset=1, limit=1, columns=["cyclesPerSample", "frequencyHz", "timeS"])
            assert not u["clockKnown"] and "meanFrequencyHz" not in u["iq"]
            close(u["points"][0][0], 1/16, 1e-8)
            assert u["points"][0][1:] == [None, None]
            for name in ["rf", "vsa", "ddc"]:
                c.call(name, **args, error=True)
        finally:
            c.close()


def large(c):
    src = c.call("open", source="demo", rf="iq", count=2_000_000)
    options = dict(src["rf"], waterfallRows=512, waterfallColumns=2048, fftSize=2048)
    page = c.call("rf", **options, fields=["waterfall"], rowCount=512)
    assert c.last_bytes < 150_000 and len(page["waterfall"]["power"]) == 4096
    end = c.call("rf", **options, firstRow=511, rowCount=1)
    assert "nextRow" not in end["waterfall"]
    first, count = end["waterfall"]["sampleRanges"][0]
    assert first + count == end["rf"]["samplesUsed"] <= 2_000_000
    combined = c.call("rf", **dict(options, overlap=.875), binCount=4096, traces=["meanPower", "psd"],
                      rowCount=512, segmentCount=4096)
    assert c.last_bytes < 400_000
    assert sum(map(len, combined["traces"].values())) == 4096
    assert len(combined["waterfall"]["power"]) == len(combined["trend"]["power"]) == 4096
    tiny = dict(src["rf"], waterfallRows=0, fftSize=16, overlap=.875, fields=["trend", "band"])
    summary = c.call("rf", **tiny)
    assert "trend" not in summary and c.last_bytes < 2000
    t = summary["rf"]["trend"]
    assert t["count"] == 999_993 and "power" not in t
    close(t["mean"], summary["rf"]["band"]["power"])
    series = c.call("rf", **tiny, segmentCount=4096)["trend"]
    assert series["firstSegment"] == 0 and series["totalSegments"] == 999_993
    assert len(series["power"]) == series["nextSegment"] == 4096 and c.last_bytes < 150_000
    assert series["power"][0] == t["first"]
    peak = c.call("rf", **tiny, firstSegment=t["highIndex"], segmentCount=1)["trend"]
    assert peak["power"] == [t["maximum"]] and peak["firstSample"] == t["highIndex"] * 2
    tail = c.call("rf", **tiny, firstSegment=999_992, segmentCount=4096)["trend"]
    assert tail["power"] == [t["last"]] and "nextSegment" not in tail
    assert tail["firstSample"] + tail["fftSize"] == 2_000_000
    close(tail["firstTimeS"], 1_999_991.5e-6)
    c.call("rf", **tiny, firstSegment=999_993, segmentCount=1, error=True)
    final = suggested(c, src, "iq", offset=1_999_999, limit=1)
    assert final["points"][0][0] == 1_999_999 and "next" not in final
    # Five 512×2048 grids exceed the derived-data budget, but their source
    # frames still fit. Reopening a discarded transform must reproduce it.
    retained = []
    for seed in range(5):
        handle = c.call("open", source="demo", rf="iq", count=600_000, seed=seed, noiseV=.001)
        args = dict(handle["rf"], fftSize=2048, waterfallRows=512, waterfallColumns=2048,
                    rowCount=1, firstColumn=113, columnCount=10, fields=["totalPower"])
        retained.append((args, c.call("rf", **args)))
    assert all(reply["waterfall"]["rows"] == 512 for _, reply in retained)
    assert c.call("rf", **retained[0][0]) == retained[0][1]
    # A hold may exceed the cache budget if all five waterfalls were kept.
    # Only the primary returns paged grids, and no transform is pinned.
    stack = dict(retained[0][0], holdFrameIds=[args["frameId"] for args, _ in retained[1:]],
                 binCount=4096, segmentCount=4096, traces=["meanPower", "maxPower"],
                 rowCount=512, firstColumn=0, columnCount=2048)
    held = c.call("rf", **stack)
    assert c.last_bytes < 410_000 and held["hold"]["frames"] == 5
    assert held["hold"]["segments"] == 5 * held["trend"]["totalSegments"]
    assert len(held["waterfall"]["power"]) == 4096
    close(sum(held["hold"]["traces"]["meanPower"]), sum(r["rf"]["totalPower"] for _, r in retained) / 5)
    assert c.call("rf", **stack) == held
    for args, expected in retained:
        assert c.call("rf", **args) == expected
    # A large fitted symbol array is paged without serializing all decisions.
    source = c.call("open", source="demo", rf="qpsk", count=2_000_000)
    args = dict(source["analysis"]["arguments"], maxSymbols=200_000, fields=["symbolCount", "peakEVM"])
    report = c.call("vsa", **args)
    assert report["total"] >= 199_999 and c.last_bytes < 3000
    tail = c.call("vsa", **args, offset=report["total"]-1, limit=256)
    assert len(tail["symbols"]) == 1 and tail["symbols"][0][0] == report["total"]-1


if __name__ == "__main__":
    client = Client()
    try:
        discovery(client)
        spectrum(client)
        trend(client)
        hold(client)
        iq(client)
        symbols(client)
        conversion(client)
        if "--large" in sys.argv:
            large(client)
    finally:
        client.close()
    with tempfile.TemporaryDirectory() as directory:
        client = Client("--root", directory)
        try:
            math_projection(client, Path(directory))
        finally:
            client.close()
    sigmf()
    print("RF MCP passed: Welch pages, multi-frame holds, zero span, waterfall, IQ, VSA peaks, DDC maps and SigMF")
