#!/usr/bin/env python3
"""Read-only check of a known-tone ScopeDesk.Records.4 pair and optional re-entry.

Do not trust the saved order, calibration or the provisional column diagram.
Use a narrow-band search and a least-squares sinusoid fit on the raw DMA
words. A separate record checks the fixed gains and relative phases. Only
the projection at the measured frequency is evaluated here. ScopeDesk tests
its actual fractional-delay filters independently in the time domain.
"""
import argparse
import cmath
import json
import math
from pathlib import Path
import struct
import sys

if __package__:
    from .verify_multi_record import check_calibration, require, verify
else:
    from verify_multi_record import check_calibration, require, verify

GROUP_HZ = 1_250_000_000
PS = 1e12
STEP = 200
TAU = math.tau


def carrier(samples, target):
    """Locate a nearby carrier, then refine it using successive phase slopes."""
    n = min(len(samples), 8192)
    x = samples[:n]
    average = sum(x)/n
    x = [(v-average)*(1-math.cos(TAU*i/n)) for i, v in enumerate(x)]

    def power(bin_index):
        # Goertzel at the DFT bins surrounding the specified reference.
        c = 2*math.cos(TAU*bin_index/n)
        q0 = q1 = 0.
        for v in x:
            q0, q1 = v + c*q0 - q1, q0
        return q0*q0 + q1*q1 - c*q0*q1

    low = math.floor((target-3e6)*n/GROUP_HZ)
    high = math.ceil((target+3e6)*n/GROUP_HZ)
    freq = max(range(low, high+1), key=power)*GROUP_HZ/n
    while n <= len(samples):
        half = n//2
        w = cmath.exp(-1j*TAU*freq/GROUP_HZ)
        a = b = 0j
        phasor = 1+0j
        for i in range(half):
            p = (1-math.cos(TAU*i/half))*phasor
            a += p*samples[i]
            b += p*samples[half+i]
            phasor *= w
        require(min(abs(a), abs(b)) > half, 'no stable carrier')
        freq += cmath.phase(b*phasor*a.conjugate())*GROUP_HZ/(TAU*half)
        n *= 2
    require(50e6 <= freq <= 500e6 and abs(freq-target) <= 3e6, 'reference frequency')
    return freq


def fit_tone(lanes, target, *, fixed=False):
    """Unweighted least squares for DC, cosine and sine, one column at a time."""
    n = len(lanes[0])
    f = target if fixed else carrier(lanes[0], target)
    a = TAU*f/GROUP_HZ
    c = [math.cos(a*k) for k in range(n)]
    s = [math.sin(a*k) for k in range(n)]
    cm, sm = sum(c)/n, sum(s)/n
    c = [x-cm for x in c]
    s = [x-sm for x in s]

    def dot(x, y):
        return math.fsum(i*j for i, j in zip(x, y))

    cc, ss, cs = dot(c, c), dot(s, s), dot(c, s)
    det = cc*ss-cs*cs
    require(det > n*n/8, 'singular tone fit')
    z, dc = [], []
    for x in lanes:
        xc, xs = dot(x, c), dot(x, s)
        u, v = (xc*ss-xs*cs)/det, (xs*cc-xc*cs)/det
        mean = sum(x)/n
        energy = dot(x, x)-n*mean*mean
        require(energy > 0 and abs(complex(u, v)) >= 24 and u*xc+v*xs >= .94*energy,
                'weak, distorted or changing tone')
        z.append(complex(u, -v))
        dc.append(mean-u*cm-v*sm)
    return f, z, dc


def characterize(f, z, dc, zero):
    dt = [cmath.phase(p/z[0])*PS/(TAU*f) for p in z]
    order = sorted(range(4), key=dt.__getitem__)
    gaps = [dt[j]-dt[i] for i, j in zip(order, order[1:])]
    require(all(110 <= gap <= 290 for gap in gaps), 'ambiguous DMA spacing')
    amplitude = math.prod(map(abs, z))**.25
    gain = [abs(v)/amplitude for v in z]
    offset = [dc[k]-zero-(sum(dc)/4-zero)*gain[k] for k in range(4)]
    skew = [dt[k]-sum(dt)/4-(order.index(k)-1.5)*STEP for k in range(4)]
    require(all(.85 <= g <= 1.18 for g in gain) and all(abs(v) <= 24 for v in offset) and
            all(abs(v) <= 55 for v in skew), 'gain, offset or skew out of range')
    # Project the four complex amplitudes onto the 5 GS/s time grid.
    relative = [z[k]*cmath.exp(-1j*TAU*f*i*STEP/PS) for i, k in enumerate(order)]
    image = max(abs(sum(v*cmath.exp(-1j*TAU*k*i/4) for i, v in enumerate(relative)))
                for k in (1, 2, 3))
    require(abs(sum(relative)) > 0, 'carrier cancelled')
    return dict(order=order, gain=gain, offset_code=offset, skew_ps=skew,
                image_dbc=20*math.log10(max(1e-12, image/abs(sum(relative)))))


def project(model, f, p, bias, zero):
    corrected = [v*cmath.exp(-1j*TAU*f*model['skew_ps'][k]/PS)/model['gain'][k]
                 for k, v in enumerate(p)]
    centers = [zero+(v-zero-model['offset_code'][k])/model['gain'][k] for k, v in enumerate(bias)]
    after = characterize(f, corrected, centers, zero)
    require(after['order'] == model['order'], 'corrected column order')
    return after


def local_residuals(lanes, model, hz, zero, full=None):
    """Look for opposite changes that a single averaged phasor can hide."""
    n = len(lanes[0])
    parts = 4 if n >= 32768 else 2
    blocks = [full] if full is not None else []
    for k in range(parts):
        window = [x[n*k//parts:n*(k+1)//parts] for x in lanes]
        _, phasors, bias = fit_tone(window, hz, fixed=True)
        blocks.append(project(model, hz, phasors, bias, zero))
    gain = max(abs(v-1) for b in blocks for v in b['gain'])
    offset = max(abs(v) for b in blocks for v in b['offset_code'])
    skew = max(abs(v) for b in blocks for v in b['skew_ps'])
    require(gain <= .004 and offset <= .6 and skew <= 3, 'local validation outside limits')
    return gain, offset, skew


def compare(first, second, target, zero, rearm=()):
    """Train on part of the first record. Require two disjoint checks."""
    require(math.isfinite(target) and 50e6 <= target <= 500e6 and abs(zero) < 128, 'expected tone or scale')
    records = (first, second, *rearm)
    require(len(rearm) in (0, 2) and all(len(r) == 4 for r in records), 'complete four-column pairs required')
    n = len(first[0])
    require(16384 <= n <= 65536 and all(len(x) == n for r in records for x in r), 'record length')
    require(all(-512 < min(x) <= max(x) < 511 for r in records for x in r), 'clipped ADC word')
    training = [x[:n//2] for x in first]
    freq, z, dc = fit_tone(training, target)
    model = characterize(freq, z, dc, zero)
    local_residuals(training, model, freq, zero)
    checks = []
    for block in ([x[n//2:] for x in first], second, *rearm):
        f, p, bias = fit_tone(block, target)
        require(abs(f-freq) <= max(10000, freq*1e-4), 'carrier drift')
        before = characterize(f, p, bias, zero)
        require(before['order'] == model['order'], 'column order changed')
        after = project(model, f, p, bias, zero)
        gain, offset, skew = local_residuals(block, model, f, zero, after)
        require(after['image_dbc'] <= max(-58, before['image_dbc']-6), 'image outside limits')
        checks.append(dict(hz=f, max_gain_error=gain, max_offset_code=offset, max_skew_ps=skew,
                           raw_image_dbc=before['image_dbc'], projected_image_dbc=after['image_dbc']))
    return dict(fit_hz=freq, columns=model, validation=checks, absolute_timebase_verified=False,
                rearm_checked=bool(rearm), writes_calibration=False)


def read_pair(folder, mhz, start):
    """Read the central part of two consecutive records after a full audit."""
    report = verify(folder)
    meta = json.loads((folder/'records.json').read_text())
    require(meta['format'] == 'ScopeDesk.Records.4' and 1 <= start < report['records'],
            'two consecutive single-input records required')
    if report['internal_reference']:
        require(mhz is None, 'internal reference frequency is fixed')
        target = meta['internalReferenceHz']
    else:
        require(mhz is not None, 'provide --mhz for a known external sine')
        target = mhz*1e6
    scale = meta['scales'][report['sampled_input']]
    groups = report['points']//4
    used = min(groups, 32768)
    require(used >= 16384, 'at least 65536 samples per record required')
    data = []
    with (folder/'samples.i16le').open('rb') as raw:
        for k in (start-1, start):
            raw.seek(8*(k*groups+(groups-used)//2))
            words = raw.read(8*used)
            require(len(words) == 8*used, 'truncated reference')
            lanes = [[], [], [], []]
            for row in struct.iter_unpack('<hhhh', words):
                for col, x in zip(lanes, row):
                    col.append(x >> 6)
            data.append(lanes)
    return meta, report, target, scale, data


def check_report(meta, saved, check):
    """Compare a completed ScopeDesk qualification with the independent result."""
    s = meta['setup']
    require(saved['binding'] == s['id'] and saved['input'] == s['sampledInput'] and
            saved['bandwidthMHz'] == s.get('bandMHz', 20) and saved['records'] == saved['rearmRecords'] == 2 and
            saved['lastReferenceTicks'] == meta['records'][-1]['header'][15] and
            saved['hardwareTrimsWritten'] is False and saved['absoluteTimebaseVerified'] is False and
            'rejection' not in saved and 'candidate' in saved, 'reference report')
    profile = saved['candidate']
    check_calibration(meta, profile, reference=True)
    expected, measured = profile['result']['fit'], check['columns']
    require(profile['confirmation']['checks'][0] == saved['independent'] and
            expected['order'] == measured['order'] and
            abs(profile['result']['trainingHz']-check['fit_hz']) <= max(10000, check['fit_hz']*1e-4),
            'reported DMA order, frequency or validation changed')
    for name, independent, limit in (('gain', 'gain', .004), ('offsetCode', 'offset_code', .6),
                                     ('skewPS', 'skew_ps', 3.)):
        require(all(abs(x-y) <= limit for x, y in zip(expected[name], measured[independent])),
                f'reported {name} disagrees with raw columns')


def analyze(folder, mhz=None, start=1, rearm=None):
    bundle = None
    if (folder/'report.json').exists() and not (folder/'records.json').exists():
        require(mhz is None and rearm is None and start == 1, 'a reference bundle takes no other options')
        bundle = folder
        folder, rearm = bundle/'first', bundle/'rearm'
    meta, report, target, scale, data = read_pair(folder, mhz, start)
    later = ()
    if rearm is not None:
        require(report['internal_reference'], 're-entry requires two internal reference archives')
        other, status, _, _, later = read_pair(rearm, None, 1)
        last, new = meta['records'][-1], other['records'][0]
        require(status['internal_reference'] and all(meta[k] == other[k] for k in
                ('setup', 'tableSHA256', 'scales', 'activeMV', 'rearmMV', 'internalReferenceHz')) and
                new['ordinal'] == last['ordinal']+1 and new['header'][14] == last['header'][15] < new['header'][15],
                're-entry binding, scale or arm sequence changed')
    check = compare(*data, target, -scale['zeroMV']/scale['mvPerCode'], rearm=later)
    if bundle is not None:
        check_report(meta, json.loads((bundle/'report.json').read_text()), check)
        check['report_verified'] = True
        if (bundle/'SYNTHETIC.txt').is_file():
            check['synthetic_fixture'] = True
    check.update(sampled_input=report['sampled_input'], records=[start, start+1], groups=len(data[0][0]),
                 internal_reference=report['internal_reference'])
    return check


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('folder', type=Path, help='single record archive or two-arm Quad reference bundle')
    parser.add_argument('--mhz', type=float, help='required only for an external sine')
    parser.add_argument('--start', type=int, default=1, help='first of two consecutive records, numbered from 1')
    parser.add_argument('--rearm', type=Path, help='next two-record internal archive from the same binding')
    args = parser.parse_args()
    try:
        print(json.dumps(analyze(args.folder, args.mhz, args.start, args.rearm), indent=2, allow_nan=False))
    except (OSError, ValueError, KeyError, IndexError, TypeError, ArithmeticError, struct.error) as error:
        sys.exit(f'Quad verification failed: {error}')
