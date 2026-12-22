"""Recompute an SD200 comparator preview from the saved numeric calibration, trim and front check.

Reads files only. No device, relay, DAC, output, or network access.
"""
import argparse
from hashlib import sha256
import json
from math import ceil, floor, isclose, isfinite
from pathlib import Path
import re
import struct

if __package__:
    from .verify_analog import SUPPORTED_PRESET_VERSION, pack_preset, unpack_sweep, validate_report
    from .verify_calibration import require, validate
    from .verify_trim import verify as verify_trim
    from .verify_manual import centers
    from .verify_levels import conversion
    from .verify_sense import record_selector, relative_selector, settings
else:
    from verify_analog import SUPPORTED_PRESET_VERSION, pack_preset, unpack_sweep, validate_report
    from verify_calibration import require, validate
    from verify_trim import verify as verify_trim
    from verify_manual import centers
    from verify_levels import conversion
    from verify_sense import record_selector, relative_selector, settings

WIDTHS = ("auto", "h1", "h5", "h10")
PATHS = ("none", "0", "1", "both")


def read(path):
    def unique(items):
        result = dict(items)
        require(len(result) == len(items), "duplicate field")
        return result

    require(path.is_file() and not path.is_symlink() and 0 < path.stat().st_size <= 1 << 20, "invalid input file")
    value = json.loads(path.read_bytes(), object_pairs_hook=unique)
    require(type(value) is dict, "expected one report")
    return value


def microvolts(text):
    require(type(text) is str and len(text) <= 10 and
            re.fullmatch(r"[+-]?(?:[0-9]{1,5}(?:\.[0-9]{1,3})?|\.[0-9]{1,3})", text),
            "use signed decimal mV with up to three fractional digits")
    whole, _, fraction = text.lstrip("+-").partition(".")
    value = int((whole or "0") + fraction.ljust(3, "0"))
    require(value <= 12_500_000, "outside the largest trigger span")
    return -value if text.startswith("-") else value


def candidates(image, inputs, side, width, held, version, *, records=False):
    """Return all legal levels on the selected table and the active and rearm voltages."""
    limit = 500 if records and version >= 224 else 100
    for step in range(-limit, limit + 1):
        try:
            if limit == 500:
                selector, channel, rising, nominal, percent = record_selector(step, inputs, side, width, held)
            else:
                selector, channel, rising, nominal, percent = relative_selector(
                    width << 10 | (step + 100) << 2 | side, inputs, single=False, held=held)
            plan, volts, _, _ = settings(image, inputs[0][0], selector, inputs[0][1],
                                         version=version, receive=True,
                                         other=inputs[1] if inputs[0] != inputs[1] else None)
        except ValueError:
            # The hardware rearm margin or an offset can exclude a grid point.
            continue
        require(plan["input"] == channel and plan["rising"] is rising and plan["levelMV"] == nominal / 1000,
                "independent selector mismatch")
        yield (step, nominal, volts[int(rising)] * 1000, volts[int(not rising)] * 1000,
               plan["lowDAC"], plan["highDAC"], percent)


def adc_point(mv, zero, step):
    """Estimate position on the signed ADC axis, with no saturation."""
    require(all(isfinite(v) for v in (mv, zero, step)) and step > 0, "invalid ADC scale")
    code = (mv-zero)/step
    span = (zero-512*step, zero+511*step)
    margin = min(mv-span[0], span[1]-mv)
    require(span[0] < span[1] and all(isfinite(v) for v in (*span, code, margin)), "invalid ADC limits")
    p = dict(code=code, marginMV=margin, inside=margin>=0)
    if p['inside']:
        near = floor(code+0.5) if code>=0 else ceil(code-0.5)
        require(-512 <= near <= 511, "ADC projection outside display")
        p.update(nearestCode=near, residualMV=zero+near*step-mv)
    return p


def describe_adc(selected, image, inputs, held):
    route = held & 255
    mask, term = (held>>8)&3, (held>>10)&3
    positions = tuple(x-4 for x in divmod(route-128, 9)) if route else (0, 0)
    i = selected["input"]
    require(positions[i] == selected["centerSteps"] and selected["tableSHA256"] == sha256(image).hexdigest(),
            "ADC plan does not match threshold")
    offsets, _, _, _ = centers(image, *inputs[0], positions, mask=mask, term=term, other=inputs[1])
    factors = conversion(image, offsets, inputs, mask, term)
    step, zero = factors[i]["mvPerCode"], factors[i]["zeroMV"]
    edge = adc_point(selected["activeMV"], zero, step)
    rearm = adc_point(selected["rearmMV"], zero, step)
    delta = edge["code"]-rearm["code"]
    require(isfinite(delta) and delta != 0 and (delta > 0) == selected["rising"], "ADC threshold order")
    return dict(selected=selected, offsetDAC=offsets[i], mvPerCode=step, zeroMV=zero,
                lowMV=zero-512*step, highMV=zero+511*step, edge=edge, rearm=rearm,
                separationCodes=abs(delta), physicalChannelsVerified=False)


def describe_steps(selected, levels):
    """Group active codes separately from complete trigger/rearm pairs."""
    index = 5 if selected["rising"] else 4
    code = selected["highDAC" if selected["rising"] else "lowDAC"]
    pair = (selected["lowDAC"], selected["highDAC"])
    active = selected["activeMV"]
    requested = selected["requestedUV"]
    result = dict(selected=selected, validSettings=len(levels),
                  distinctEdgeCodes=len({p[index] for p in levels}),
                  distinctPairs=len({p[4:6] for p in levels}),
                  sameEdgeUV=[p[1] for p in levels if p[index] == code],
                  samePairUV=[p[1] for p in levels if p[4:6] == pair])
    require(selected["nominalUV"] in result["samePairUV"], "selected setting not on grid")
    for label, sign in (("lower", -1), ("upper", 1)):
        choices = (p for p in levels if p[index] != code and sign * (p[2] - active) > 0)
        other = min(choices, default=None, key=lambda p: (abs(p[2] - active),
                    abs(p[1] - requested), abs(p[1]), p[1]))
        if other is not None:
            result[label] = dict(nominalUV=other[1], lowDAC=other[4], highDAC=other[5],
                                 activeMV=other[2], rearmMV=other[3])
    return result


def check_steps(actual, expected):
    """Validate the nested report, including absent neighbors and integer arrays."""
    def verify(got, want, name):
        if type(want) is dict:
            require(type(got) is dict and got.keys() == want.keys(), f"invalid fields in {name}")
            for key, value in want.items():
                verify(got[key], value, name+"."+key)
        elif type(want) is list:
            require(type(got) is list and len(got) == len(want), f"invalid levels in {name}")
            for a, b in zip(got, want):
                verify(a, b, name)
        elif type(want) is float:
            require(type(got) in (int, float) and isfinite(got) and
                    isclose(got, want, rel_tol=1e-12, abs_tol=1e-9), f"invalid estimate in {name}")
        else:
            require(type(got) is type(want) and got == want, f"invalid value in {name}")

    verify(actual, expected, "steps")


def predict(root, version, card, channel, rising, level, width="auto", *,
            records=False, center=(0, 0), ac="none", load="none", shared=False, fine=False, steps=False, adc=False,
            desk=False):
    require(type(steps) is bool and type(adc) is bool and not (steps and adc), "choose steps or ADC")
    require(type(version) is int and 159 <= version <= SUPPORTED_PRESET_VERSION and
            card in ("A", "B") and type(channel) is int and channel in (0, 1) and
            type(rising) is bool and type(records) is bool and type(shared) is bool and
            (not shared or card == "A") and width in WIDTHS and ac in PATHS and load in PATHS,
            "invalid preview configuration")
    require(len(center) == 2 and all(type(x) is int and -4 <= x <= 4 for x in center), "invalid center")
    require(type(fine) is bool and (not fine or records), "fine steps apply to full-rate records")
    requested = microvolts(level)
    first, second = center
    route = 128 + (first + 4) * 9 + second + 4 if first or second else 0
    held = route | PATHS.index(ac) << 8 | PATHS.index(load) << 10
    require(records or shared or not held, "single-card stream requires high-Z DC at zero")
    require(type(desk) is bool, "invalid evidence layout")
    prefix = f"{card}-" if desk else f"v{version}-{card}-"
    report = read(root / (prefix + "calibration.json"))
    rid = report["registryID"]
    data = validate(report, card, rid, version)
    verify_trim(read(root / (prefix + "adc-trim.json")), data, card, rid, version)
    _, props = validate_report(read(root / (prefix + "front.json")), "front-" + card.lower(),
                               data, rid, version)
    field = props.get("AnalogSweep")
    if field is None:
        field = pack_preset(props["AnalogRangeMV"], props["AnalogBandwidthMHz"], version)
    inputs = unpack_sweep(field, version)
    mv, band = inputs[channel]
    preview = max(version, 224) if fine else version
    unit = mv // 2 if records and preview >= 224 else mv * 5 // 2
    require(abs(requested) <= mv * 250, "outside this trigger span")
    levels = list(candidates(data, inputs, channel + 2 * int(not rising), WIDTHS.index(width), held, preview,
                             records=records))
    require(levels and levels[0][1] <= requested <= levels[-1][1], "outside the valid trigger and rearm interval")
    best = min(levels, key=lambda t: (abs(t[2] - requested / 1000),
                                      abs(t[1] - requested), abs(t[0]), t[0]))
    step, nominal, active, rearm, low, high, pct = best
    delta = active - requested / 1000
    require(abs(delta) * 1000 <= unit, "gap exceeds one grid step")
    loaded = bool(PATHS.index(load) & (1 << channel))
    result = dict(card=card, registryID=rid, tableSHA256=sha256(data).hexdigest(), version=version,
                rangeMV=mv, bandwidthMHz=500 if loaded and band == 300 else band, presetField=field,
                pathKey=field | held << 16, input=channel, rising=rising, shared=shared,
                acquisition="records" if records else "stream", centerSteps=center[channel],
                impedanceOhms=50 if loaded else 1_000_000, qualifiedBandwidthMHz=band,
                coupling="AC" if PATHS.index(ac) & (1 << channel) else "DC", requestedUV=requested,
                hysteresisPercent=pct, step=step, nominalUV=nominal, activeMV=active, rearmMV=rearm,
                errorMV=delta, lowDAC=low, highDAC=high, applied=False, voltageVerified=False)
    if records and preview >= 224:
        result["stepUV"] = unit
    if preview != version:
        result["previewVersion"] = preview
    if adc:
        return describe_adc(result, data, inputs, held)
    return describe_steps(result, levels) if steps else result


def check(row, expected):
    require(expected["version"] >= 223, "use a v223 or later host preview")
    require(set(row) == set(expected), "missing or unknown preview fields")
    for key, value in expected.items():
        provided = row[key]
        if type(value) is float:
            ok = (type(provided) in (int, float) and isfinite(provided)
                  and isclose(provided, value, rel_tol=1e-12, abs_tol=1e-9))
        else:
            ok = type(value) is type(provided) and value == provided
        require(ok, f"preview mismatch in {key}")


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("folder", type=Path)
    ap.add_argument("card", choices=("A", "B"))
    ap.add_argument("channel", type=int, choices=(0, 1))
    ap.add_argument("slope", choices=("rising", "falling"))
    ap.add_argument("millivolts")
    ap.add_argument("width", nargs="?", choices=WIDTHS, default="auto")
    ap.add_argument("--version", type=int, required=True)
    ap.add_argument("--records", action="store_true")
    ap.add_argument("--shared", action="store_true")
    kind = ap.add_mutually_exclusive_group()
    kind.add_argument("--steps", action="store_true", help="include identical codes and adjacent trigger levels")
    kind.add_argument("--adc", action="store_true", help="project the two comparator thresholds onto the signed ADC axis")
    ap.add_argument("--fine", action="store_true", help="model v224 full-rate settings with an older numeric table")
    ap.add_argument("--center", nargs=2, type=int, default=(0, 0))
    ap.add_argument("--ac", choices=PATHS, default="none")
    ap.add_argument("--load", choices=PATHS, default="none")
    ap.add_argument("--check", type=Path, help="also compare the signed host's saved preview")
    args = ap.parse_args()
    if args.adc and args.check and args.version < 259:
        ap.error("ADC projection reports require host v259 or later")
    if args.steps and args.check and args.version < 255:
        ap.error("step reports require host v255 or later")
    if args.fine and (not args.records or args.check):
        ap.error("--fine requires --records and cannot be combined with --check")
    try:
        expected = predict(args.folder, args.version, args.card, args.channel,
                           args.slope == "rising", args.millivolts, args.width, records=args.records,
                           center=args.center, ac=args.ac, load=args.load, shared=args.shared, fine=args.fine, steps=args.steps, adc=args.adc)
        if args.check:
            (check_steps if args.steps or args.adc else check)(read(args.check), expected)
        print(json.dumps(dict(offline=True, matchedHostReport=bool(args.check), prediction=expected),
                         indent=2, allow_nan=False))
    except (ValueError, OSError, OverflowError, TypeError, IndexError, KeyError, struct.error) as error:
        ap.error(str(error))


if __name__ == "__main__":
    main()
