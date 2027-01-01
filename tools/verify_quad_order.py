#!/usr/bin/env python3
"""Check raw DMA column order using short-lag correlations. No calibration.

For a sufficiently correlated broadband input, adjacent samples should be
more alike than samples farther apart. The transition across a group
boundary matters: omitting it cannot distinguish forward from reverse.
This is a diagnostic for disconnected captures, not a timebase test.
"""
import argparse
import itertools
import json
import math
from pathlib import Path

if __package__:
    from .verify_quad_tone import read_pair
else:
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


def inspect(pair):
    """Rank independently in each quarter. Do not seed from archive labels."""
    if len(pair) != 2 or any(len(r) != 4 for r in pair):
        raise ValueError('two four-column records required')
    n = len(pair[0][0])
    if n < 16384 or any(len(c) != n for r in pair for c in r):
        raise ValueError('short or uneven ADC columns')
    records = []
    for lanes in pair:
        quarters = [rank([c[k*n//4:(k+1)*n//4] for c in lanes]) for k in range(4)]
        records.append(dict(**rank(lanes), quarters=quarters))
    order = records[0]['order']
    # Require repeatability and a positive signal. These are rejection
    # criteria for this heuristic, not confidence limits or timing bounds.
    consistent = all(r['order'] == order and r['mean_adjacent'] >= 0.08 and r['margin'] > 0
                     for rec in records for r in [rec, *rec['quarters']])
    return dict(candidate=order if consistent else None, records=records, groups_per_record=n,
                writes_calibration=False, absolute_timebase_verified=False)


def analyze(folder):
    meta, report, _, scale, pair = read_pair(folder, None, 1)
    result = inspect(pair)
    return dict(**result, input=report['sampled_input'], band_mhz=meta['setup'].get('bandMHz', 20),
                matches_decode=result['candidate'] == scale['columns'])


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('folders', type=Path, nargs='+', help='two-record internal reference archives')
    args = parser.parse_args()
    try:
        reports = [analyze(folder) for folder in args.folders]
    except (ValueError, OSError, KeyError, TypeError, IndexError) as error:
        parser.error(str(error))
    print(json.dumps(reports, indent=2, allow_nan=False))
    if not all(report['matches_decode'] for report in reports):
        raise SystemExit(1)
