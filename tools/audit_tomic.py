"""Inspect a redacted PXIe-5160 calibration-cache report or SD200E01 file.

No device access. Validate receipt data before decoding. Return only counts
and failing setting identifiers. No new calibration data or DAC payloads.
"""
import argparse
import json
import math
from pathlib import Path
import struct
import sys

if __package__:
    from .calibration_map import (layout, control_keys, DC, HIGH_Z)
    from .verify_calibration import validate, require
    from .verify_edge_record import verify_capture
else:
    from calibration_map import (layout, control_keys, DC, HIGH_Z)
    from verify_calibration import validate, require
    from verify_edge_record import verify_capture

MAX_BYTES = 1 << 20
IDENTITY = {'A', 'B'}
REPORT = {'expected', 'count', 'uniform', 'sha256', 'actual', 'offset', 'version', 'card',
          'numeric', 'matched', 'pciRestored', 'changes', 'registryID', 'failure',
          'elapsedUS', 'pageRestored'}


def unique_pairs(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs), 'duplicate JSON key')
    return result


def read(path):
    def reject(_):
        raise ValueError('invalid JSON number')
    with path.open('rb') as fd:
        blob = fd.read(MAX_BYTES + 1)
    require(len(blob) <= MAX_BYTES, 'oversize calibration report')
    return json.loads(blob, object_pairs_hook=unique_pairs, parse_constant=reject)


def f32_interval(v):
    """Closed hull of double values which could round to a stored float."""
    if not math.isfinite(v):
        raise ValueError('only finite float32 values have rounding intervals')
    if v < 0.:
        low, high = f32_interval(-v)
        return -high, -low
    if v == 0.:
        return -2.**-150, 2.**-150
    n = struct.unpack('<I', struct.pack('<f', v))[0]
    def adjacent(m):
        return struct.unpack('<f', struct.pack('<I', m))[0]
    # Use the last finite bin's width at the positive overflow boundary.
    above = adjacent(n+1) if n < 0x7f7fffff else 2.**128
    return (v + adjacent(n-1)) / 2., (v + above) / 2.


def comparator(mid, slope, rising):
    """A double slope is used before the stored 32-bit float is available."""
    errors = []
    if not 1. <= slope <= 2640.:
        errors.append('managerSlope')
    else:
        a, b = f32_interval(slope)
        a, b = max(1., a), min(2640., b)
        lo = 0 if rising else int(.035*a)
        hi = 0 if rising else int(.035*b)
        if not 1536 + lo <= mid <= 2560 + hi:
            errors.append('managerMidpoint')
    if not (512 <= mid <= 3584 and 1000. <= slope <= 5000.):
        errors.append('previewGuard')
    return errors


def front(mid, span, zero, gain, mv):
    errors = []
    requested = mv / 1000.
    if not math.isfinite(span) or span <= 0.:
        errors.append('managerRange')
    else:
        lo, hi = f32_interval(span)
        if hi < requested or lo > 1.5 * requested:
            errors.append('managerRange')
        if not math.isfinite(zero) or f32_interval(abs(zero))[0] > .1 * min(hi, 1.5 * requested):
            errors.append('managerResidual')
    if not (8192 <= mid <= 57344 and -requested <= zero <= requested and
            requested * .5 <= span <= requested * 1.5 and 32 <= gain <= 2e6):
        errors.append('previewGuard')
    elif not (0 <= zero * gain + mid + .5 < 65536):
        errors.append('centerCode')
    return errors


def inspect(report, allow_fixture=False):
    require(type(report) is dict, 'object required')
    capture = 'format' in report
    table = report['table'] if capture else report
    require(type(table) is dict and set(table) == REPORT, 'unknown calibration report shape')
    card, rid, version = table['card'], table['registryID'], table['version']
    require(type(card) is str and card in IDENTITY and type(version) is int and
            (90 if capture else 88) <= version <= 0xffff and type(rid) is str and
            3 <= len(rid) <= 18 and rid == hex(int(rid, 16)) and int(rid, 16)>0, 'identity')
    require(type(table['numeric']) is str and type(table['sha256']) is str and
            all(type(table[k]) is list for k in ('expected', 'actual')), 'table type')
    data = validate(table, card, rid, version)
    source = 'calibrationReport'
    if capture:
        source = report['source']
        require(source == 'driverCache' or (allow_fixture and source == 'fixture'), 'capture source')
        verify_capture(report, card, rid, version, source=source)
    result = dict(card=card, version=version, source=source, imageSHA256=table['sha256'],
                  voltageScaleVerified=False, independentTimebaseVerified=False,
                  groups={}, issues=[])
    def record(group, setting, errors, weight=1):
        counts = result['groups'].setdefault(group, dict(checked=0, flagged=0))
        counts['checked'] += weight
        if errors:
            result['issues'].append(dict(group=group, setting=setting, reasons=errors))
            counts['flagged'] += weight

    def get(pos, fmt='I'):
        return struct.unpack_from('<'+fmt, data, pos)[0]
    hi, lo = get(8040), get(8044)
    record('tdc', 'interval', [] if 60 <= lo < hi <= 200 else
           ['managerEndpoints'] if lo < hi <= 255 else ['interval'])
    for adc in range(4):
        errors = [label for i, label in enumerate(('offset', 'gain', 'phase'))
                  if get(18048 + 96*i + 4*adc) > 1023]
        record('adc', str(adc), errors)

    slopes, comps = {}, {}
    for field, pos, tag, d in control_keys():
        if field == 114:
            slopes[d[0xb0], int(d[0x40]), round(1000*d[0x58])] = get(pos, 'f')
        elif d[0x38] <= 1:
            ch = d[0x38]
            if field == 7:
                record('vcap', f'{ch}/{round(1000*d[0x58])}mV',
                       [] if get(pos) <= 65535 else ['width'])
            elif field == 10:
                k = ch, d[0x70] == 10280, d[0x78] == 10470
                comps.setdefault(k, {})[d[0x68]] = get(pos, 'I' if tag == 1 else 'f')
            elif field == 1:
                record('edgeDelay', f'{ch}/{d[0x70]}',
                       [] if math.isfinite(get(pos, 'f')) else ['nonfinite'])
    for (ch, rising, high), values in sorted(comps.items()):
        key = f'{ch}/' + ('rising' if rising else 'falling') + ('/high' if high else '/low')
        record('comparator', key, comparator(values[0], values[1], rising))

    selected = {}
    for entry in layout():
        f, ch, mode, z, coupling, band, mv = entry.key
        if f in (11, 12, 13) and mode == 4 and mv != 631:
            k = ch, z, coupling, band, mv
            selected.setdefault(k, {})[f] = get(entry.offset, 'I' if f == 11 else 'f')
    require(len(selected)==144 and len(comps)==8, 'incomplete calibration layout')
    for (ch, z, coupling, band, mv), c in sorted(selected.items()):
        kind = 'DC+AC' if z==HIGH_Z else 'DC' if coupling==DC else 'AC'
        key = f'{ch}/{z}ohm/{kind}/{band}MHz/{mv}mV'
        errors = front(c[11], c[12], c[13], slopes[2*ch,z,mv], mv)
        record('front', key, errors, 2 if z == HIGH_Z else 1)
    result['distinctFrontRows'] = len(selected)
    result['flagged'] = bool(result['issues'])
    return result


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('report', type=Path, nargs='+')
    p.add_argument('--fixture', action='store_true', help='also accept a synthetic SD200E01 test fixture')
    args = p.parse_args()
    results = []
    for path in args.report:
        try:
            results.append(inspect(read(path), allow_fixture=args.fixture))
        except (OSError, ValueError, TypeError, AttributeError, LookupError, RecursionError,
                OverflowError, struct.error, RuntimeError):
            sys.exit(f'Cannot verify calibration evidence in {path.name}')
    print(json.dumps(results, indent=2, allow_nan=False))
    return 2 if any(r['flagged'] for r in results) else 0


if __name__ == '__main__':
    sys.exit(main())
