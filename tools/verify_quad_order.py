#!/usr/bin/env python3
"""Check raw DMA column order using short-lag correlations. No calibration.

For a sufficiently correlated broadband input, adjacent samples should be
more alike than samples farther apart. The transition across a group
boundary matters: omitting it cannot distinguish forward from reverse.
This is a diagnostic for disconnected captures, not a timebase test.
"""
import argparse
import array
import base64
import sys
import itertools
import json
import math
from pathlib import Path

if __package__:
    from . import verify_live_reference as reference
    from .verify_quad_tone import read_pair
else:
    import verify_live_reference as reference
    from verify_quad_tone import read_pair


def correlation(a, b):
    n = len(a)
    x, y = sum(a), sum(b)
    xx = n*sum(v*v for v in a)-x*x
    yy = n*sum(v*v for v in b)-y*y
    if xx <= 0 or yy <= 0:
        raise ValueError('constant ADC column')
    return (n*sum(v*w for v, w in zip(a, b))-x*y)/math.sqrt(xx*yy)


def rank(lanes):
    cols = range(4)
    scores = {}
    for i, j in itertools.permutations(cols, 2):
        scores[i, j, 0] = correlation(lanes[i], lanes[j])
        scores[i, j, 1] = correlation(lanes[i][:-1], lanes[j][1:])

    def score(p):
        return (sum(scores[a, b, 0] for a, b in zip(p, p[1:])) + scores[p[3], p[0], 1])/4

    best, second = sorted(((score(p), p) for p in itertools.permutations(cols)), reverse=True)[:2]
    return dict(order=list(best[1]), mean_adjacent=best[0], margin=best[0]-second[0])


def _record(lanes):
    n = len(lanes[0])
    quarters = [rank([c[k*n//4:(k+1)*n//4] for c in lanes]) for k in range(4)]
    return dict(**rank(lanes), quarters=quarters)


def _agrees(record, order):
    # These cutoffs reject weak or conflicting evidence. They are not
    # confidence limits and do not bound absolute timing error.
    return all(r['order'] == order and r['mean_adjacent'] >= 0.08 and r['margin'] > 0
               for r in [record, *record['quarters']])


def inspect(pair):
    """Rank independently in each quarter. Do not seed from archive labels."""
    if len(pair) != 2 or any(len(r) != 4 for r in pair):
        raise ValueError('two four-column records required')
    n = len(pair[0][0])
    if n < 16384 or any(len(c) != n for r in pair for c in r):
        raise ValueError('short or uneven ADC columns')
    records = [_record(lanes) for lanes in pair]
    order = records[0]['order']
    consistent = all(_agrees(rec, order) for rec in records)
    return dict(candidate=order if consistent else None, records=records, groups_per_record=n,
                writes_calibration=False, absolute_timebase_verified=False)


def step_order(rows):
    """Read raw words in storage order, without applying the decoder permutation."""
    if len(rows) < 2:
        raise ValueError('need repeated ADC entries')
    first = rows[0]['ordinal']
    order = None
    rejected = []
    margin, adjacent = math.inf, math.inf
    for index, row in enumerate(rows):
        if row['ordinal'] != first + index or row['pointsPerInput'] != 131072:
            raise ValueError('missing step or wrong length')
        raw = array.array('h')
        raw.frombytes(base64.b64decode(row['diagnosticSamples'], validate=True))
        if sys.byteorder != 'little':
            raw.byteswap()
        if len(raw) != row['pointsPerInput'] or any(word & 63 for word in raw):
            raise ValueError('invalid step ADC codes')
        record = _record([raw[i::4] for i in range(4)])
        if order is None:
            order = record['order']
        if not _agrees(record, order):
            rejected.append(row['ordinal'])
        for part in record['quarters']:
            margin = min(margin, part['margin'])
            adjacent = min(adjacent, part['mean_adjacent'])
    return dict(candidate=None if rejected else order, records=len(rows), quarter_windows=4*len(rows),
                rejected_ordinals=rejected, minimum_quarter_margin=margin,
                minimum_quarter_correlation=adjacent, writes_calibration=False, absolute_timebase_verified=False)


def analyze_calibration(path):
    """Verify the step receipts, then audit order independently on every rearm."""
    data = reference._read(path, 'calibration')
    if not isinstance(data, dict) or not isinstance(data.get('correction'), dict) or 'quadInput' not in data['correction']:
        raise ValueError('expected a four-core comparator calibration')
    audit = reference.alignment(data)
    result = step_order(data['receipts'])
    return dict(**result, port=audit['port'], input=audit['channel'], rising=audit['rising'],
                band_mhz=audit['bandwidthMHz'], matches_decode=result['candidate'] == [0, 2, 1, 3])


def analyze(folder):
    meta, report, _, scale, pair = read_pair(folder, None, 1)
    result = inspect(pair)
    return dict(**result, input=report['sampled_input'], band_mhz=meta['setup'].get('bandMHz', 20),
                matches_decode=result['candidate'] == scale['columns'])


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--calibration', action='store_true', help='read live-ref-calibrate-disconnected 5gs JSON')
    parser.add_argument('paths', type=Path, nargs='+', help='reference archives or calibration receipts')
    args = parser.parse_args()
    try:
        check = analyze_calibration if args.calibration else analyze
        reports = [check(path) for path in args.paths]
    except (ValueError, OSError, KeyError, TypeError, IndexError, OverflowError) as error:
        parser.error(str(error))
    print(json.dumps(reports, indent=2, allow_nan=False))
    if not all(report['matches_decode'] for report in reports):
        raise SystemExit(1)
