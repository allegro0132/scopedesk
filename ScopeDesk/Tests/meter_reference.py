"""Independent CSV measurements for every voltmeter and counter mode.

All edge times are fixed before sampling the two piecewise linear clocks.
Neither the desktop model nor the built-in simulator generates these data.
"""
from bisect import bisect_right
import math
from pathlib import Path
from statistics import pstdev
import sys
import tempfile

sys.dont_write_bytecode = True
from mcp_session import Client

RATE = 192_000
GATES, WIDTH = 313, 173
PREFIX, FIRST, EXTRA = 37, 19, 11
LENGTH = GATES * WIDTH
TOTAL = PREFIX + FIRST + LENGTH + EXTRA + 1


def near(actual, expected):
    assert math.isclose(actual, expected, rel_tol=3e-10, abs_tol=5e-11), (actual, expected)


def clock(initial, period, width):
    rises, falls, samples = [], [], [-1.0] * TOTAL
    for k in range(LENGTH // int(period) + 1):
        rise = initial + period * k + (k % 5) * .25
        fall = rise + width + (k % 3) * .25
        if fall + 3 >= LENGTH:
            break
        rises.append(rise)
        falls.append(fall)
        for i in range(int(rise) - 2, int(fall) + 4):
            samples[PREFIX + FIRST + i] = max(-1, min(1, (i - rise) / 2, (fall - i) / 2))
    return samples, rises, falls


def pages(client, tool, query):
    rows = []
    while True:
        report = client.call(tool, **query, limit=79, offset=len(rows), bins=17)[tool]
        assert report['total'] == GATES and report['plan']['width'] == WIDTH
        assert report['plan']['sharedBoundary'] == (tool == 'counter')
        assert report['plan']['remainder'] == EXTRA + (tool == 'dmm')
        assert report['readings']
        rows.extend(report['readings'])
        if 'next' not in report:
            break
        assert report['next'] == len(rows)
    assert len(rows) == GATES and report['latest'] == rows[-1]
    stats = report['statistics']
    values = [row['value'] for row in rows]
    near(stats['minimum'], min(values))
    near(stats['maximum'], max(values))
    near(stats['mean'], math.fsum(values) / len(values))
    near(stats['sigma'], pstdev(values))
    for i, row in enumerate(rows):
        assert (row['index'], row['first'], row['count']) == (i, FIRST + i * WIDTH, WIDTH + (tool == 'counter'))
    assert len(report['trend']) == 17 and sum(b['count'] for b in report['trend']) == GATES
    for block in report['trend']:
        group = rows[block['index']:block['index'] + block['count']]
        near(block['values']['mean'], math.fsum(x['value'] for x in group) / len(group))
        assert block['alerts'] == sum(x['status'] != 'ok' for x in group)
    return rows, report


def meter(client, fid, volts):
    truth = []
    for gate in range(GATES):
        first = PREFIX + FIRST + gate * WIDTH
        x = volts[first:first + WIDTH]
        dc = math.fsum(x) / WIDTH
        rms = math.sqrt(math.fsum(v * v for v in x) / WIDTH)
        ac = pstdev(x)
        ohms = dc / .025 - .25
        truth.append(dict(dc=dc, ac=ac, rms=rms, peakToPeak=max(x) - min(x),
                          currentDC=dc / .2, currentAC=ac / .2, currentRMS=rms / .2,
                          resistance=ohms, continuity=ohms, diode=dc,
                          dBV=20 * math.log10(ac), dBm=10 * math.log10(1000 * ac * ac / 75)))
    for mode in truth[0]:
        query = dict(frameId=fid, channel='A0', first=FIRST, mode=mode, gateS=WIDTH / RATE)
        if mode.startswith('current'):
            query.update(shuntOhms=.2)
        if mode in ('resistance', 'continuity', 'diode'):
            query.update(testCurrentA=.025)
            if mode != 'diode':
                query.update(leadOhms=.25)
            if mode == 'continuity':
                query.update(continuityOhms=25)
        if mode == 'dBm':
            query.update(loadOhms=75)
        if mode == 'dc':
            query.update(relative=.625, fullScale=.173, upperLimit=.05, lowerLimit=-.1)
        rows, report = pages(client, 'dmm', query)
        for k, row in enumerate(rows):
            expected = truth[k][mode]
            near(row['absolute'], expected)
            near(row['value'], expected - query.get('relative', 0))
            if mode == 'continuity':
                assert row['continuous'] == (expected <= 25)
            if mode == 'dc':
                value = expected - .625
                assert row['status'] == ('overload' if abs(value) > .173 else
                                         'above' if value > .05 else 'below' if value < -.1 else 'ok')
        if mode == 'dc':
            assert {row['status'] for row in rows} == {'ok', 'above', 'below', 'overload'}
            assert report['alerts'] == sum(row['status'] != 'ok' for row in rows)
    return GATES * len(truth[0])


def counter(client, fid, rises, falls, other):
    def gate(edges, n):
        return edges[bisect_right(edges, n * WIDTH):bisect_right(edges, (n + 1) * WIDTH)]

    truth = []
    for i in range(GATES):
        first, last = bisect_right(rises, i * WIDTH), bisect_right(rises, (i + 1) * WIDTH)
        a, b = gate(rises, i), gate(other, i)
        periods = len(a) - 1
        period = (a[-1] - a[0]) / periods
        high = math.fsum(falls[k] - rises[k] for k in range(first, last - 1)) / periods
        frequency = RATE / period
        second = RATE * (len(b) - 1) / (b[-1] - b[0])
        delay = next(t for t in b if t >= a[0]) - a[0]
        truth.append(dict(frequency=frequency, period=period / RATE, positiveWidth=high / RATE,
                          negativeWidth=(period - high) / RATE, duty=100 * high / period, totalize=len(a),
                          rpm=60 * frequency / 23, deviation=(frequency / 6500 - 1) * 1e6,
                          ratio=frequency / second, interval=delay / RATE))
    for mode in truth[0]:
        query = dict(frameId=fid, channel='A1', first=FIRST, mode=mode, gateSamples=WIDTH,
                     threshold=0, hysteresis=.15, minimumPulseSamples=3)
        if mode in ('ratio', 'interval'):
            query.update(other='B0', otherThreshold=2, otherHysteresis=.1, otherFalling=True)
        if mode == 'rpm':
            query.update(pulsesPerRevolution=23)
        if mode == 'deviation':
            query.update(nominalHz=6500, tolerancePPM=2500)
        rows, report = pages(client, 'counter', query)
        assert report['totalEdges'] == len(rises) and report['rejectedPulses'] == 0
        for i, row in enumerate(rows):
            times = gate(rises, i)
            near(row['value'], truth[i][mode])
            near(row['firstEdge'], FIRST + times[0])
            near(row['lastEdge'], FIRST + times[-1])
            near(row['directHz'], len(times) * RATE / WIDTH)
            near(row['jitterSamples'], pstdev([b - a for a, b in zip(times, times[1:])]))
            if mode == 'interval':
                near(row['stopEdge'], FIRST + times[0] + truth[i]['interval'] * RATE)
            if mode == 'deviation':
                d = truth[i]['deviation']
                assert row['status'] == ('above' if d > 2500 else 'below' if d < -2500 else 'ok')
    rows, report = pages(client, 'counter', dict(frameId=fid, channel='A1', first=FIRST, gateSamples=WIDTH,
                                                falling=True, method='direct', threshold=0, hysteresis=.15))
    for i, row in enumerate(rows):
        near(row['value'], len(gate(falls, i)) * RATE / WIDTH)
    assert report['totalEdges'] == len(falls)
    return GATES * (len(truth[0]) + 1)


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as root:
        v = [.625 + .193 * math.sin(i / 2023) + .031 * math.cos(.83 * i) + .01 * math.sin(.051 * i)
             for i in range(TOTAL)]
        a, up, down = clock(8.375, 29.5, 9.625)
        b, ref, _ = clock(14.625, 43.25, 15.375)
        path = Path(root) / 'meter.csv'
        with path.open('w') as output:
            output.write('time_s,A0,A1,B0\n')
            for i in range(TOTAL):
                output.write(f'{(i + 701) / RATE},{v[i]},{a[i]},{2 - b[i]}\n')
        c = Client('--root', root)
        try:
            f = c.call('open', source='file', file=path.name, first=PREFIX)
            assert f['sourceFirst'] == PREFIX
            n = meter(c, f['frameId'], v)
            m = counter(c, f['frameId'], up, down, ref)
            print(f'Independent voltage and timing CSV matched {n} DMM and {m} counter gates across all modes')
        finally:
            c.close()
