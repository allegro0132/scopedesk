"""Cross-check mV requests against the independent calibrated comparator model."""
import argparse
import copy
from functools import lru_cache
from hashlib import sha256
import json
from pathlib import Path
from struct import unpack_from
import subprocess
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_analog import SWEEP_ITEMS, pack_preset, unpack_sweep
from tools.verify_calibration import validate
from tools.check_threshold import candidates as calibrated_levels, check, describe_steps, check_steps, describe_adc, adc_point


def verify(reader, source, card, expected=None, statistics=None):
    with source.open("rb") as stream:
        header = stream.read(128)
        version = unpack_from("<Q", header)[0] - 0x51600000 + 5
        image = stream.read(28672)
    assert len(image) == 28672 and (expected is None or expected == image)
    digest = sha256(image).hexdigest()
    detailed = version >= 255
    reply = subprocess.run([reader, source.parent, source, "--threshold-steps" if detailed else "--thresholds", card],
                           stdout=subprocess.PIPE, check=True, timeout=180)
    result = json.loads(reply.stdout)
    rows = [x["selected"] for x in result] if detailed else result
    measurements = []
    if version >= 259:
        preview = subprocess.run([reader, source.parent, source, "--threshold-adc", card],
                                 stdout=subprocess.PIPE, check=True, timeout=180)
        measurements = json.loads(preview.stdout)
        assert len(measurements) == len(rows)
        assert adc_point(-512, 0, 1)["nearestCode"] == -512 and adc_point(511, 0, 1)["nearestCode"] == 511
        for mv in (-512.01, 511.01):
            outside = adc_point(mv, 0, 1)
            assert outside["inside"] is False and outside["marginMV"] < 0 and "nearestCode" not in outside
        for mv in (-1.5, 1.5):
            assert adc_point(mv, 0, 1)["nearestCode"] == (2 if mv > 0 else -2)
    counts = dict(card=card, tableSHA256=digest, settings=0, edgeCodes=0, pairs=0,
                  samePair=0, sameEdge=0, otherRearm=0, lower=0, upper=0, previews=len(rows))
    def add(step):
        counts["settings"] += step["validSettings"]
        counts["edgeCodes"] += step["distinctEdgeCodes"]
        counts["pairs"] += step["distinctPairs"]
        counts["samePair"] += len(step["samePairUV"]) > 1
        counts["sameEdge"] += len(step["sameEdgeUV"]) > 1
        counts["otherRearm"] += step["samePairUV"] != step["sameEdgeUV"]
        counts["upper"] += "upper" in step
        counts["lower"] += "lower" in step
    assert len(rows) == (2016 if card == "A" else 1008)

    @lru_cache(maxsize=None)
    def candidates(inputs, side, width, held, records):
        result = list(calibrated_levels(image, inputs, side, width, held, version, records=records))
        assert len(result) >= 100
        return result

    n = shifted = different = improved = 0
    cases = [("stream", k) for k in range(31)] + [("records", k) for k in range(32)]
    wide_count = 0
    for mode, k in cases:
        field = pack_preset(*SWEEP_ITEMS[k], version) if k < 30 else 0xd000 + 30 * 4 + 15
        if k == 31:
            field = pack_preset(1000, 300, version)
        inputs = unpack_sweep(field, version)
        for pair in ([False, True] if card == "A" else [False]):
            held = 0
            if k == 30 and (pair or mode == "records"):
                held = (128 + 2 * 9 + 5) | (1 << 8) | (2 << 10)
            if k == 31:
                held = (128 + 5 * 9 + 3) | (2 << 8) | (3 << 10)
            for side in range(4):
                channel, up = side & 1, side < 2
                mv, band = inputs[channel]
                unit = mv * 5 // 2
                request = (1 if up else -1) * (16 * unit + unit // 2)
                for width in range(4):
                    precise = mode == "records" and version >= 224
                    levels = candidates(inputs, side, width, held, precise)
                    point = min(levels, key=lambda t: (abs(t[2] - request / 1000),
                                                        abs(t[1] - request), abs(t[0]), t[0]))
                    step, nominal, active, rearm, low, high, pct = point
                    row = rows[n]
                    n += 1
                    z = 50 if held & (1 << (10 + channel)) else 1_000_000
                    coupling = "AC" if held & (1 << (8 + channel)) else "DC"
                    bw = 500 if z == 50 and band == 300 else band
                    center = divmod((held & 255) - 128, 9)[channel] - 4 if held else 0
                    wide_count += bw == 500
                    expected = dict(card=card, registryID="0x1c8", tableSHA256=digest, version=version,
                                    presetField=field, pathKey=field | held << 16, rangeMV=mv,
                                    bandwidthMHz=bw, input=channel, rising=up, shared=pair,
                                    acquisition=mode, centerSteps=center, coupling=coupling,
                                    impedanceOhms=z, qualifiedBandwidthMHz=band, requestedUV=request,
                                    hysteresisPercent=pct, step=step, nominalUV=nominal, activeMV=active,
                                    rearmMV=rearm, errorMV=active-request/1000, lowDAC=low, highDAC=high,
                                    applied=False, voltageVerified=False)
                    if precise:
                        expected["stepUV"] = mv // 2
                        assert nominal == step * (mv // 2)
                        previous = min(abs(x[2] - request/1000.) for x in levels if x[0] % 5 == 0)
                        assert abs(expected["errorMV"]) <= previous
                        improved += abs(expected["errorMV"]) < previous
                    check(row, expected)
                    if measurements:
                        projection = describe_adc(expected, image, inputs, held)
                        actual = measurements[n-1]
                        check_steps(actual, projection)
                        if n == 1 or held and channel == 0 and width == 0:
                            for name in ("edge", "rearm"):
                                for prop, value in actual[name].items():
                                    changed = copy.deepcopy(actual)
                                    changed[name][prop] = int(value) if type(value) is bool else value+1
                                    try:
                                        check_steps(changed, projection)
                                    except ValueError:
                                        continue
                                    raise AssertionError(f"unchecked projection field {name}.{prop}")
                    if detailed:
                        comparison = describe_steps(expected, levels)
                        check_steps(result[n-1], comparison)
                        add(comparison)
                    if n == 1:
                        for field_name, original in expected.items():
                            damaged = row.copy()
                            damaged[field_name] = (int(original) if type(original) is bool else
                                                   original+"!" if type(original) is str else original+1)
                            try:
                                check(damaged, expected)
                            except ValueError:
                                continue
                            raise AssertionError(f"unchecked preview field {field_name}")
                    shifted += bool(held)
                    different += abs(step) != (80 if precise else 16)
    assert n == len(rows) and wide_count == (32 if card == "A" else 16)
    print(card, digest[:12], n, "nearest, including", shifted, "offset paths,", wide_count, "wide 50 ohm,", different, "away from inner step")
    if version >= 224:
        assert improved > 0
        print(card, improved, "strict improvements among", sum(x["acquisition"] == "records" for x in rows), "record settings")
    if measurements:
        points = [row[k] for row in measurements for k in ("edge","rearm")]
        counts["adc"] = dict(projections=len(points), outside=sum(not p["inside"] for p in points),
                             smallestMarginMV=min(p["marginMV"] for p in points),
                             largestResidualMV=max(abs(p["residualMV"]) for p in points if p["inside"]),
                             minimumSeparationCodes=min(row["separationCodes"] for row in measurements),
                             maximumSeparationCodes=max(row["separationCodes"] for row in measurements))
        print(card, "ADC threshold projections", counts["adc"])
    if detailed:
        assert counts["settings"] >= counts["pairs"] >= counts["edgeCodes"] >= n
        assert counts["upper"] == counts["lower"] == n
        print(card, counts["settings"], "legal levels,", counts["samePair"], "same pair,",
              counts["otherRearm"], "same edge with alternate rearm,", n*2, "neighbors")
        if statistics is not None:
            statistics.append(counts)
    return rows


def main():
    assert __debug__
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reader", type=Path)
    parser.add_argument("fixture", type=Path)
    parser.add_argument("--model", type=Path)
    parser.add_argument("--archive", type=Path)
    parser.add_argument("--version", type=int)
    parser.add_argument("--ni", type=Path, help="also run NI-SCOPE 26.8 on a virtual CPU for both archived tables")
    parser.add_argument("--report", type=Path, help="new file for the virtual comparison summary")
    args = parser.parse_args()
    if args.ni or args.report:
        if not (args.ni and args.report and args.model and args.archive and args.version):
            parser.error("--ni and --report require both binaries and an archived session")
        if args.report.exists() or args.report.is_symlink():
            parser.error("refusing to replace a comparison report")
        sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tools"))
        from trace_thresholds import check as check_ni
        boards = []
        statistics = []
    for card in "AB":
        verify(args.reader, args.fixture, card)
    if any([args.model, args.archive, args.version]):
        assert args.model and args.archive and args.version
        with TemporaryDirectory(dir=args.fixture.parent) as tmp:
            for card in "AB":
                report = json.loads((args.archive / f"v{args.version}-{card}-calibration.json").read_bytes())
                image = validate(report, card, report["registryID"], args.version)
                binary = Path(tmp) / (card + ".bin")
                subprocess.run([args.model, binary, "--levels-numeric"], input=image, check=True, timeout=120)
                rows = verify(args.reader, binary, card, image, statistics if args.ni else None)
                if args.ni:
                    boards.append(check_ni(args.ni, image, card, rows))
    if args.ni:
        assert [item["card"] for item in boards] == ["A", "B"]
        assert sum(item["activeAndRearm"] for item in boards) == 3024
        assert len({item["tableSHA256"] for item in boards}) == 2
        result = dict(session=args.version, comparison="virtual", applied=False, voltageVerified=False,
                      model="NI-SCOPE 26.8", boards=boards)
        if statistics:
            assert len(statistics) == 2 and sum(x["previews"] for x in statistics) == 3024
            result["thresholdSteps"] = statistics
        with args.report.open("x") as output:
            print(json.dumps(result, indent=2, sort_keys=True, allow_nan=False), file=output)
        print("NI comparator and scaling checks", sum(b["integerCodes"] for b in boards), "codes")


if __name__ == "__main__":
    main()
