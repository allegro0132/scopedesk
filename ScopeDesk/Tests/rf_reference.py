"""Exercise RF tools through MCP using independent, file-backed transmitters."""
import cmath
import hashlib
import json
import math
from pathlib import Path
from random import Random
import struct
import sys
import tempfile

sys.dont_write_bytecode = True
from mcp_session import Client


RATE, D = 4_000_000, 4
BASEBAND = RATE / D
CENTER = 915_000_000
PAIR = dict(channel='I', quadrature='Q')


def near(actual, expected, error=1e-10):
    assert abs(actual - expected) <= error, (actual, expected, error)


def sigmf(client, root, name, values, offset=0, start=0, skip=0):
    iq = isinstance(values[0], complex)
    samples = [v for z in values for v in (z.real, z.imag)] if iq else values
    data = struct.pack(f'<{len(samples)}d', *samples)
    metadata = {
        'global': {
            'core:datatype': 'cf64_le' if iq else 'rf64_le', 'core:version': '1.2.6',
            'core:sample_rate': RATE, 'core:offset': offset, 'core:sha512': hashlib.sha512(data).hexdigest(),
            'core:extensions': [dict(name='scopedesk', version='1.0.0', optional=True)],
            'scopedesk:unit': 'V', 'scopedesk:start_s': start,
        },
        'captures': [{'core:sample_start': offset, 'core:frequency': CENTER}],
        'annotations': [],
    }
    (root / (name + '.sigmf-data')).write_bytes(data)
    path = root / (name + '.sigmf-meta')
    path.write_text(json.dumps(metadata))
    frame = client.call('open', source='file', file=path.name, first=skip, count=len(values) - skip)
    assert frame['channels'] == (['I', 'Q'] if iq else ['A0'])
    assert frame['sourceFirst'] == offset + skip and frame['count'] == len(values) - skip
    near(frame['startS'], start + skip / RATE, 1e-14)
    return frame


def convert(client, frame, lo, phase=0, first=0, trim=0):
    channels = PAIR if frame['channels'] == ['I', 'Q'] else dict(channel='A0')
    count = frame['count'] - first - trim
    child = client.call('ddc', frameId=frame['frameId'], first=first, count=count, **channels,
                        decimation=D, centerHz=lo, phaseDegrees=phase, bandwidthHz=300_000)
    assert child['parentFrameId'] == frame['frameId'] and child['channels'] == ['I', 'Q']
    assert child['parentFirst'] == first and child['parentCount'] == count and child['unit'] == 'V'
    report = child['ddc']
    radius = report['delaySamples']
    assert report['filterTaps'] == 2 * radius + 1 and radius > 0
    assert report['centerHz'] == CENTER + lo and report['outputRateHz'] == BASEBAND
    # Keep exactly those source-grid points with both FIR wings inside the gate.
    a = frame['sourceFirst'] + first
    grid = range(((a + radius + D - 1) // D) * D, a + count - radius, D)
    assert report['sourceFirst'] == grid[0] and report['sourceStride'] == D
    assert report['inputFirst'] == grid[0] - frame['sourceFirst']
    assert child['sourceMap']['parentFrameId'] == frame['frameId']
    assert child['sourceMap']['sourceFirst'] == grid[0] and child['sourceMap']['sourceStride'] == D
    assert report['trimLeft'] == grid[0] - a and report['trimRight'] == a + count - 1 - grid[-1]
    assert child['count'] == len(grid)
    near(child['startS'], frame['startS'] + (grid[0] - frame['sourceFirst']) / RATE, 1e-14)
    near(child['intervalS'], D / RATE, 1e-16)
    return child['frameId'], grid


def spectrum(client, fid, waveform):
    # Three overlapping Blackman records. Use a direct DFT in signed frequency
    # order and compute energy independently from the weighted time samples.
    n, first = 256, 71
    step = BASEBAND / n
    page = client.call('rf', frameId=fid, **PAIR, first=first, count=2*n, fftSize=n, overlap=0.5,
                       window='blackman', impedanceOhms=50, channelCenterHz=-5*step,
                       channelWidthHz=10*step, channelSpacingHz=17*step,
                       binCount=n, traces=['meanPower', 'maxPower', 'minPower', 'psd'],
                       waterfallRows=2, waterfallColumns=32, rowCount=2)
    rf = page['rf']
    assert rf['isComplex'] and rf['segmentCount'] == 3 and rf['binCount'] == n
    sine = [math.sin(math.pi * k / n) ** 2 for k in range(n)]
    w = [0.36 * t + 0.64 * t*t for t in sine]
    norm = sum(a*a for a in w)
    near(rf['rbwHz'], BASEBAND * norm / sum(w)**2)
    twiddle = [cmath.exp(-1j * math.tau * k / n) for k in range(n)]
    energy, records = 0, []
    for start in (first, first + n//2, first + n):
        x = [waveform[start + k] * w[k] for k in range(n)]
        energy += sum(abs(z)**2 for z in x) / (2 * norm)
        records.append([abs(sum(z * twiddle[j*k % n] for j, z in enumerate(x)))**2 / (2 * n * norm)
                        for k in range(-n//2, n//2)])
    near(rf['totalPower'], energy / 3)
    near(rf['band']['dBm'], 10 * math.log10(1000 * energy / (3 * 50)))
    means = [sum(v) / 3 for v in zip(*records)]
    assert rf['peak']['bin'] == means.index(max(means)) == n//2 - 5
    near(rf['peak']['frequencyHz'], -5 * step)
    for k, values in enumerate(zip(*records)):
        for key, expected in [('meanPower', means[k]), ('maxPower', max(values)), ('minPower', min(values)),
                              ('psd', means[k] / step)]:
            near(page['traces'][key][k], expected, 1e-14)
    waterfall = page['waterfall']
    assert waterfall['sampleRanges'] == [[first, n], [first + n//2, 3*n//2]]
    assert len(waterfall['power']) == 64
    for row, group in enumerate([records[:1], records[1:]]):
        for col in range(32):
            expected = max(max(segment[col*8:col*8+8]) for segment in group)
            near(waterfall['power'][32*row + col], expected, 1e-14)
    main = sum(means[n//2-10:n//2])
    near(rf['channel']['main']['power'], main)
    for side, delta in [('lower', -17), ('upper', 17)]:
        adjacent = sum(means[n//2-10+delta:n//2+delta])
        near(rf['channel'][side + 'DBc'], 10 * math.log10(adjacent / main))


def multitone(client, root):
    lo, phase = -321_456.25, 37
    offset, start = 137, -0.008473
    step = BASEBAND / 256
    tones = [(0.7, -5.37 * step, 0.71), (0.07, -22.52 * step, -0.4), (0.14, 12.02 * step, 1.38)]

    def wanted(t):
        return sum(cmath.rect(a, math.tau * f * t + p) for a, f, p in tones)

    # A strong out-of-band tone aliases onto the main carrier if the data are
    # decimated without filtering. The record clock and sample origin differ.
    data = []
    for k in range(6427):
        t = start + k / RATE
        image = cmath.rect(0.65, math.tau * (BASEBAND + tones[0][1]) * t)
        data.append((wanted(t) + image) * cmath.rect(1, math.tau * lo * t))
    parent = sigmf(client, root, 'complex', data, offset, start, skip=11)
    fid, grid = convert(client, parent, lo, phase, first=23, trim=13)
    expected = [wanted(start + (k - offset) / RATE) * cmath.rect(1, -math.radians(phase)) for k in grid]
    raw = client.call('samples', frameId=fid, mode='raw', count=len(grid))['samples']
    actual = list(map(complex, raw['I'], raw['Q']))
    assert len(actual) == len(grid)
    near(max(abs(x - y) for x, y in zip(actual, expected)), 0, 2e-5)
    columns = ['sample', 'sourceSample', 'parentSample', 'timeS', 'i', 'q', 'frequencyHz']
    for pos in (0, len(grid) - 11):
        page = client.call('iq', frameId=fid, **PAIR, columns=columns, offset=pos, limit=11)
        assert page['order'] == columns and len(page['points']) == 11
        assert page.get('next') == (11 if pos == 0 else None)
        for k, (index, source, parent_index, t, i, q, hz) in enumerate(page['points'], pos):
            assert index == k and source == grid[k] and parent_index == source - parent['sourceFirst']
            near(t, start + (grid[k] - offset) / RATE, 1e-14)
            near(complex(i, q), actual[k])
            if k == 0:
                assert hz is None
            else:
                near(hz, cmath.phase(actual[k] / actual[k-1]) * BASEBAND / math.tau, 1e-8)
    iq = page['iq']
    near(iq['envelopeRMS'], math.sqrt(sum(abs(x)**2 for x in actual) / len(actual)))
    near(iq['meanFrequencyHz'], sum(cmath.phase(b / a) for a, b in zip(actual, actual[1:]))
         * BASEBAND / (math.tau * (len(actual) - 1)), 1e-7)
    spectrum(client, fid, actual)
    return len(grid)


def rrc(t, beta):
    # Normalized square-root raised cosine, T=1. The second removable pole
    # falls between samples for beta=0.35 and 40 samples per symbol.
    # https://www.mathworks.com/help/signal/ref/rcosdesign.html
    if t == 0:
        return 1 + beta * (4 / math.pi - 1)
    u = math.pi * t
    x = 4 * beta * t
    return (math.sin((1-beta)*u) + x * math.cos((1+beta)*u)) / (u * (1 - x*x))


def qam(client, root):
    # A nonuniform finite constellation exercises measured reference RMS.
    rng = Random(8172)
    levels = (-3, -1, 1, 3)
    tx = [complex(rng.choice(levels), rng.choice(levels)) / math.sqrt(10) for _ in range(240)]
    sps, delay, beta = 40, 17, 0.35
    lo, residual, angle, level = 1_000_000, -381.25, 0.42, 0.41
    # Directly superpose shifted transmit pulses and perturb one known symbol.
    # Its timestamp is fractional on the decimated time grid.
    defect, radius = 119, 10 * sps
    pulse = [rrc(k / sps, beta) for k in range(-radius, radius + 1)]
    wave = [0j] * (len(tx) * sps + 2 * radius)
    for k, z in enumerate(tx):
        if k == defect:
            z += 0.12 - 0.08j
        for j, h in enumerate(pulse):
            wave[k*sps + j] += z * h
    base = wave[radius-delay:radius-delay + len(tx)*sps]
    signal = [(z * cmath.rect(level, math.tau * (lo + residual) * k / RATE + angle)).real
              for k, z in enumerate(base)]
    fid, grid = convert(client, sigmf(client, root, 'real-if', signal), lo)
    for k in (0, len(grid) - 1):
        raw = client.call('samples', frameId=fid, mode='raw', first=k, count=1)['samples']
        near(complex(raw['I'][0], raw['Q'][0]),
             base[grid[k]] * cmath.rect(level, math.tau * residual * grid[k] / RATE + angle), 0.001)
    span, first, trim = 16, 1, 2
    args = dict(frameId=fid, **PAIR, first=first, count=len(grid)-first-trim, modulation='qam16',
                symbolRateHz=RATE/sps, rrcRollOff=beta, rrcSpan=span)
    columns = ['index', 'sample', 'sourceSample', 'i', 'q', 'idealI', 'idealQ', 'decision',
               'evmPercent', 'magnitudeErrorPercent', 'phaseErrorDeg']
    rx = []
    while True:
        page = client.call('vsa', **args, columns=columns, offset=len(rx), limit=67)
        assert page['order'] == columns and page['symbols']
        rx.extend(page['symbols'])
        if 'next' not in page:
            break
        assert page['next'] == len(rx) < len(tx)
    report = page['vsa']
    assert report['reliable'] and report['uniqueDecisions'] == 16, report
    near(report['timingOffsetSamples'], (delay - grid[first]) % sps / D, 0.05)
    near(report['frequencyOffsetHz'], residual, 0.5)
    near(report['gain'], level * math.sqrt(sps / D), 0.005)
    # A full receive pulse and a 12-sample fractional-delay wing on either side.
    margin = span * sps // 2 + 12 * D
    lo_tick, hi_tick = grid[first] + margin, grid[-1-trim] - margin
    sent = [(k, delay + k*sps) for k in range(len(tx)) if lo_tick <= delay + k*sps <= hi_tick]
    assert report['symbolCount'] == len(rx) == len(sent)
    # Only the single global quarter-turn ambiguity of blind 16QAM is allowed.
    # Use the actual transmitted sequence, without consulting receiver decisions.
    symbols = [complex(r[3], r[4]) for r in rx]
    rotation = min((1, 1j, -1, -1j),
                   key=lambda u: sum(abs(z - u*tx[k])**2 for z, (k, _) in zip(symbols, sent)))
    phase0 = angle + math.tau * residual * grid[first] / RATE
    near(rotation * cmath.rect(1, math.radians(report['phaseOffsetDeg'])), cmath.rect(1, phase0), 0.005)
    reference = math.sqrt(sum(abs(tx[k])**2 for k, _ in sent) / len(sent))
    near(report['referenceRMS'], reference)
    errors = []
    for j, ((k, tick), row, z) in enumerate(zip(sent, rx, symbols)):
        index, sample, source, _, _, i, q, decision, evm, magnitude, phase = row
        assert index == j and 0 <= decision < 16
        near(source, tick, 0.2)
        near(sample, (tick - grid[0]) / D, 0.05)
        known = rotation * tx[k]
        near(complex(i, q), known)
        near(complex(levels[decision % 4], levels[decision // 4]) / math.sqrt(10), known)
        errors.append(100 * abs(z - known) / reference)
        near(evm, errors[-1])
        near(magnitude, 100 * (abs(z) - abs(known)) / reference)
        near(phase, math.degrees(cmath.phase(z / known)))
    worst = errors.index(max(errors))
    assert sent[worst][0] == defect and report['peakEVM']['index'] == worst
    near(report['peakEVM']['timeS'], sent[worst][1] / RATE, 0.2 / RATE)
    rms = math.sqrt(sum(e*e for e in errors) / len(errors))
    near(report['evmPeakPercent'], max(errors))
    near(report['evmRMSPercent'], rms)
    near(report['merDB'], -20 * math.log10(rms/100))
    assert 0.8 < rms < 1.5 and 12 < max(errors) < 17
    return len(rx), rms


def main():
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder)
        client = Client('--root', root)
        try:
            points = multitone(client, root)
            symbols, evm = qam(client, root)
            print(f'Independent SigMF matched {points} IQ samples, Blackman DFT and ACPR, '
                  f'{symbols} real-IF 16QAM symbols ({evm:.3f}% EVM)')
        finally:
            client.close()


if __name__ == '__main__':
    main()
