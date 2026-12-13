"""Cross-check MCP against known PWM intervals and continuous NRZ transitions.

The fixtures are time-column CSV files generated independently of ScopeDesk's
simulator. The reference crossing times are specified before sampling.
"""
import cmath
import math
from pathlib import Path
from random import Random
from statistics import pstdev
import sys
import tempfile

sys.dont_write_bytecode = True
from mcp_session import Client

RATE = 10_000_000


def capture(client, root, samples):
    path = root / 'reference.csv'
    path.write_text('time_s,A0\n' + ''.join(
        f'{(i + 15) / RATE:.10f},{v:.17g}\n' for i, v in enumerate(samples)))
    return client.call('open', source='file', file=path.name)['frameId']


def pwm(client, root):
    rng = Random(824)
    checked = 0
    for low_active in (False, True):
        for size in (6, 30, 123, 200, 300, 805):
            periods = [(rng.randint(2, 10), rng.randint(2, 20)) for _ in range(size)]
            active, idle = (0.2, 3.2) if low_active else (3.2, 0.2)
            samples = [idle] * 11
            for on, off in periods:
                samples.extend([active] * on + [idle] * off)
            samples.extend([active] * 5)
            fid = capture(client, root, samples)
            seen = []
            while len(seen) < size:
                page = client.call('pwm', frameId=fid, channel='A0', activeLow=low_active,
                                   minDutyPercent=20, maxDutyPercent=75, limit=113, offset=len(seen))['pwm']
                assert page['total'] == size and page['cycles']
                seen.extend(page['cycles'])
                assert page.get('next') == (len(seen) if len(seen) < size else None)
            assert len(seen) == size
            for row, (on, off) in zip(seen, periods):
                duty = 100 * on / (on + off)
                assert math.isclose(row['dutyPercent'], duty) and row['periodSamples'] == on + off
                assert (row['highSamples'], row['lowSamples']) == ((off, on) if low_active else (on, off))
                assert math.isclose(row['frequencyHz'], RATE / (on + off))
                assert bool(row['issues']) == (duty < 20 or duty > 75)
            checked += size
    return checked


def integrity(client, root, rng, ui, first, low, high, count):
    # Piecewise linear ramps. Each 10% and 90% crossing lies more than
    # one sample inside the ramp so interpolation has a known exact result.
    edges = []
    bit = 1
    for _ in range(count):
        center = (bit + 0.243 + rng.uniform(-0.066, 0.066)) * ui
        duration = rng.uniform(10.5, min(16, 0.55 * ui))
        edges.append((center, duration))
        bit += rng.choice([1, 1, 1, 2, 3, 5])
    samples = []
    index = 0
    for i in range(int(edges[-1][0] + 2 * ui)):
        if index + 1 < count and i > edges[index][0] + edges[index][1] / 2:
            index += 1
        center, duration = edges[index]
        fraction = max(0, min(1, 0.5 + (i - center) / duration))
        samples.append(low + (high - low) * (1 - fraction if index % 2 else fraction))

    end = len(samples) - 9
    query = dict(frameId=capture(client, root, samples), channel='A0', first=first, count=end - first,
                 low=low, high=high, maskWidthUI=0.891, maskHeight=0.671, uiSamples=ui)
    report = client.call('integrity', **query)['integrity']
    assert report['crossings'] == count
    phase = cmath.phase(sum(cmath.exp(2j * math.pi * x / ui) for x, _ in edges)) * ui / (2 * math.pi)
    reference = [phase + round((x - phase) / ui) * ui for x, _ in edges]
    errors = [x - t for (x, _), t in zip(edges, reference)]
    eye = report['eye']
    assert math.isclose(pstdev(errors), eye['tieSamples']['sigma'], abs_tol=1e-9)
    assert math.isclose(1 - 6 * pstdev(errors) / ui, eye['eyeWidthUI'], abs_tol=1e-10)
    assert math.isclose(eye['eyeHeight'], high - low, abs_tol=1e-8)
    for i, key in enumerate(('rising', 'falling')):
        expected = [d * 0.8 for x, d in edges[i::2]]
        measured = report[key]['durationSamples']
        assert measured['count'] == len(expected)
        assert math.isclose(sum(expected) / len(expected), measured['mean'], abs_tol=1e-9)

    events = []
    for offset in range(0, count, 103):
        page = client.call('integrity', **query, eventType='tie', offset=offset, limit=103, fields=['timing'])
        events.extend(page['integrity']['timing']['events'])
    assert len(events) == count
    for i, event in enumerate(events):
        x = edges[i][0]
        assert event['index'] == i and event['first'] == int(x) and event['rising'] == (i % 2 == 0)
        assert abs(event['crossingSample'] - x) < 2e-9 and abs(event['referenceSample'] - reference[i]) < 2e-9
        assert abs(event['tieSamples'] - errors[i]) < 2e-9 and abs(event['tieS'] * RATE - errors[i]) < 2e-9

    spans = []
    for i in range(first, end):
        if (abs(((i - phase) / ui) % 1 - 0.5) <= query['maskWidthUI'] / 2 and
                abs((samples[i] - low) / (high - low) - 0.5) <= query['maskHeight'] / 2):
            if spans and sum(spans[-1]) == i:
                spans[-1][1] += 1
            else:
                spans.append([i, 1])
    assert eye['maskHits'] == sum(n for _, n in spans) and eye['maskEvents'] == len(spans)
    decoded = []
    for offset in range(0, len(spans), 57):
        page = client.call('integrity', **query, offset=offset, limit=57, fields=['eye'])
        decoded.extend([v['first'], v['count']] for v in page['integrity']['eye']['violations'])
    assert decoded == spans
    return len(spans)


def main():
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder)
        client = Client('--root', root)
        try:
            cycles = pwm(client, root)
            rng = Random(456)
            cases = [(31.25, 5, -1.2, 2.1, 587), (100 / 3, 12, 0, 1, 511),
                     (58.875, 21, 1.1, 3.7, 741), (25.1, 4, -1.5, -0.5, 345)]
            spans = sum(integrity(client, root, rng, *case) for case in cases)
            print(f'Independent CSV matched {cycles} PWM cycles, {sum(c[-1] for c in cases)} edge times '
                  f'and TIE values, {spans} mask intervals')
        finally:
            client.close()


if __name__ == '__main__':
    main()
