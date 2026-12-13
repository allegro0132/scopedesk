"""Compare independent 24-bit WAV and serial PCM fixtures with the stdio service."""
from itertools import product
import math
from pathlib import Path
from random import Random
import sys
import tempfile
import wave

sys.dont_write_bytecode = True
from mcp_session import Client

RATE = 48000
SCALE = 1 << 23


def near(actual, expected, tolerance):
    assert abs(actual - expected) < tolerance, (actual, expected, tolerance)


def integer(x):
    value = round(x * SCALE)
    assert -SCALE <= value < SCALE
    return value


def wav(client, root):
    # A non-coherent single tone, H2/H3, DC and one nonharmonic in-band spur.
    count = 49157
    f = 997.3125
    samples = []
    content = bytearray()
    for i in range(count):
        a = 2 * math.pi * i / RATE
        v = (.5 * math.sin(f * a + .7) + .001 * math.sin(2 * f * a + .11)
             + .0005 * math.sin(3 * f * a - .8) + .00005 * math.sin(4131.59 * a) + .1)
        samples.append(integer(v))
        content.extend(samples[-1].to_bytes(3, 'little', signed=True))
    with wave.open(str(root / 'reference.wav'), 'wb') as output:
        output.setparams((1, 3, RATE, 0, 'NONE', 'NONE'))
        output.writeframes(content)
    page = client.call('open', source='file', file='reference.wav', first=31, count=count - 50)
    args = dict(frameId=page['frameId'], channel='PCM0', first=117, count=count - 250)
    row = client.call('audio', **args)['audio']
    assert row['unit'] == 'FS' and 'dBV' not in row and row['clippedSamples'] == 0
    near(row['fundamentalHz'], f, 1e-5)
    near(row['dBFS'], 20 * math.log10(.5), 1e-5)
    near(row['thdPercent'], math.hypot(.2, .1), 1e-5)
    near(row['snrDB'], 80, .005)
    residual = math.sqrt(.002**2 + .001**2 + .0001**2)
    near(row['thdnPercent'], 100 * residual / math.hypot(1, residual), 1e-5)
    near(row['sinadDB'], -20 * math.log10(residual), .001)
    region = samples[148:148 + args['count']]
    near(row['dc'], sum(region) / len(region) / SCALE, 1e-12)
    near(row['rms'], math.sqrt(sum(v * v for v in region) / len(region)) / SCALE, 1e-12)
    narrow = client.call('audio', **args, lowHz=100, highHz=2500)['audio']
    assert [h['order'] for h in narrow['harmonics']] == [2]
    near(narrow['thdPercent'], .2, 1e-5)
    near(narrow['thdnPercent'], .2 / math.hypot(1, .002), 1e-5)
    print(f"24-bit WAV {row['fundamentalHz']:.6f} Hz  {row['dBFS']:.5f} dBFS  "
          f"THD {row['thdPercent']:.7f}%  THD+N {row['thdnPercent']:.7f}%  SNR {row['snrDB']:.4f} dB")


def serial(client, root):
    # TDM with 4 x 32-bit slots, 24 valid bits, active-low FS, no delay,
    # falling edge and permuted pins. Includes an idle prefix and long pulses.
    count = 512
    values = [[integer(.6 * math.cos(math.tau * i * (j + 1) / 32)) for i in range(count)] for j in range(4)]
    hz = RATE * 4 * 32 * 4
    with (root / 'tdm.csv').open('w') as output:
        output.write('time_s,A0,A1,B0\n0,1,1,0\n')
        tick = 1
        for i in range(count):
            for j in range(4):
                word = values[j][i] << 8
                for k in range(32):
                    sd = (word >> (31 - k)) & 1
                    sync = int(j != 0 or k >= 2)
                    for clock in [1, 1, 0, 0]:
                        output.write(f'{tick / hz},{clock},{sync},{sd}\n')
                        tick += 1
    bus = client.call('open', source='file', file='tdm.csv')
    pins = dict(frameId=bus['frameId'], protocol='tdm', data='B0', clock='A0', select='A1',
                slots=4, slotBits=32, wordBits=24, bitDelay=0, fallingClock=True, frameActiveLow=True)
    report = client.call('decode', **pins, limit=1)
    assert report['total'] == count * 4 and report['errorCount'] == 0
    assert report['events'][0]['first'] == 3
    scan = client.call('detect', frameId=bus['frameId'])
    assert scan.get('protocol') == 'tdm', scan
    best = scan['candidates'][0]
    assert best['evidence']['edgeSource'] == 'dataTransitions'
    assert best['evidence']['polaritySource'] == 'shortPulse'
    assert best['evidence']['delaySource'] == best['evidence']['widthSource'] == 'paddingCandidate'
    assert best['evidence']['ambiguity'] == 'slotLayout' and '4x32' in best['evidence']['possibleLayouts']
    inferred = best['decode']
    assert all(inferred[key] == pins[key] for key in pins if key != 'slotBits'), inferred
    selected = [3, 0, 2]
    pcm = client.call('pcm', **inferred, slotIndices=selected)
    assert pcm['channels'] == [f'PCM{i}' for i in selected] and pcm['count'] == count
    assert pcm['eventMap'] == dict(stride=4, offsets={f'PCM{i}': i for i in selected})
    raw = client.call('samples', frameId=pcm['frameId'], mode='raw')
    for slot in selected:
        name = f'PCM{slot}'
        assert raw['samples'][name] == [v / SCALE for v in values[slot]]
        a = client.call('audio', frameId=pcm['frameId'], channel=name)['audio']
        near(a['fundamentalHz'], 1500 * (slot + 1), .0001)
        near(a['dBFS'], 20 * math.log10(.6), .0001)
    print(f'Independent TDM fixture matched {count * len(selected)} signed PCM samples and three fitted tones')


def multichannel(client, root):
    # Verify the upper TDM slot limit end to end. The three-bit delay is
    # explicit and wraps into the previous frame's otherwise unused padding.
    count, slots, width, bits, delay = 72, 32, 24, 20, 3
    scale = 1 << (bits - 1)
    words = [[((i * 12869 + j * 99317) % (2 * scale)) - scale
              for i in range(count)] for j in range(slots)]
    words[31][0:4] = [-scale, scale - 1, -1, 0]
    length = slots * width
    hz = RATE * length * 4
    with (root / 'wide.csv').open('w') as output:
        output.write('time_s,A0,A1,B0\n0,0,0,0\n')
        tick = 1
        for cycle in range(delay + length * count):
            fs = int(cycle % length == 0 and cycle < length * count)
            frame, phase = divmod(cycle - delay, length)
            slot, bit = divmod(phase, width)
            sd = (words[slot][frame] >> (bits - 1 - bit)) & 1 if frame >= 0 and bit < bits else 0
            for clock in (0, 0, 1, 1):
                output.write(f'{tick / hz},{sd},{clock},{fs}\n')
                tick += 1
    bus = client.call('open', source='file', file='wide.csv')
    pins = dict(frameId=bus['frameId'], protocol='tdm', data='A0', clock='A1', select='B0',
                slots=slots, slotBits=width, wordBits=bits, bitDelay=delay)
    report = client.call('decode', **pins, offset=count * slots - 1, limit=1)
    assert report['errorCount'] == 0 and report['total'] == count * slots
    assert report['events'][0]['fields']['slot'] == '31' and report['events'][0]['fields']['bits'] == '20'
    client.call('pcm', **pins, error=True)
    client.call('pcm', **pins, slotIndices=list(range(9)), error=True)
    for group in range(4):
        chosen = list(range(31 - group, -1, -4))
        pcm = client.call('pcm', **pins, slotIndices=chosen)
        assert pcm['channels'] == [f'PCM{n}' for n in chosen] and pcm['count'] == count
        assert pcm['eventMap'] == dict(stride=slots, offsets={f'PCM{n}': n for n in chosen})
        assert pcm['metadata']['details']['sourceFirst'] == str(1 + 4 * delay + 2)
        assert pcm['analysis']['arguments']['channel'] == pcm['channels'][0]
        near(pcm['intervalS'], 1 / RATE, 1e-14)
        raw = client.call('samples', frameId=pcm['frameId'], mode='raw')['samples']
        for n in chosen:
            assert raw[f'PCM{n}'] == [value / scale for value in words[n]]
        client.call('close', frameId=pcm['frameId'])
    print(f'32-slot TDM matched {slots * count} signed 20-bit samples in four reordered groups')


def matrix(client, root):
    """Generate the wire samples independently, including both WS/FS polarities."""
    rng = Random(512345)
    count, formats, checked = 20, 0, 0
    for bus, bits, falling, active_low in product(
            ['i2s', 'lj', 'rj', 'tdm'], [8, 16, 20, 24, 32], [True, False], [False, True]):
        slots = rng.choice([2, 3, 4, 7, 8]) if bus == 'tdm' else 2
        width = rng.choice([b for b in [8, 16, 20, 24, 32, 48, 64] if b >= bits])
        scale = 1 << (bits - 1)
        delay = rng.choice([0, 1, 2, 5, 10]) if bus == 'tdm' else int(bus == 'i2s')
        length = width * slots
        rate = rng.choice([8000, 16000, 22050, 32000, 44100, 48000, 96000])
        ratio = rng.choice([4, 5, 6, 7])
        hz = rate * length * ratio
        values = [[rng.randrange(-scale, scale) for _ in range(count)] for _ in range(slots)]
        lead = width - bits if bus == 'rj' else 0
        path = root / 'matrix.csv'
        tick = 1
        with path.open('w') as output:
            output.write(f'time_s,A0,A1,B0\n0,0,{int(falling)},{int(active_low)}\n')
            for k in range(count * length + delay):
                frame, phase = divmod(k - delay, length)
                slot, bit = divmod(phase, width)
                sync = int((k % length < (1 if bus == 'tdm' else width)) != active_low)
                sd = 0
                if frame >= 0 and lead <= bit < lead + bits:
                    sd = (values[slot][frame] >> (bits - 1 - bit + lead)) & 1
                for j in range(ratio):
                    clock = int((j >= ratio // 2) != falling)
                    output.write(f'{tick / hz},{sd},{clock},{sync}\n')
                    tick += 1
        page = client.call('open', source='file', file=path.name)
        opts = dict(frameId=page['frameId'], protocol=bus, data='A0', clock='A1', select='B0',
                    wordBits=bits, slotBits=width, fallingClock=falling, frameActiveLow=active_low)
        if bus == 'tdm':
            opts.update(slots=slots, bitDelay=delay)
        summary = client.call('decode', **opts, limit=0)
        assert summary['total'] == count * slots and summary['errorCount'] == 0, (opts, summary)
        order = rng.sample(range(slots), slots)
        pcm = client.call('pcm', **opts, slotIndices=order)
        assert pcm['count'] == count and pcm['channels'] == [f'PCM{s}' for s in order], (opts, pcm)
        assert math.isclose(1 / pcm['intervalS'], rate, rel_tol=1e-8), (opts, pcm)
        data = client.call('samples', frameId=pcm['frameId'], mode='raw')['samples']
        for slot in order:
            assert data[f'PCM{slot}'] == [x / scale for x in values[slot]], (opts, slot)
            checked += count
        assert pcm['eventMap'] == dict(stride=slots, offsets={f'PCM{s}': s for s in order})
        # Drop the first MSB, then trace back through a permuted selection.
        start = 2 + ratio * (delay + lead) + ratio // 2
        window = dict(opts, first=start, count=tick - start)
        clipped = client.call('pcm', **window, slotIndices=order)
        link = clipped['eventMap']
        assert link['stride'] == slots and clipped['count'] == count - 1, (opts, clipped)
        pos = 9
        for slot in [order[-1], order[0]]:
            offset = link['offsets'][f'PCM{slot}'] + link['stride'] * pos
            event = client.call('decode', **window, offset=offset, limit=1)['events'][0]
            first = 1 + ratio * ((pos + 1) * length + slot * width + delay + lead) + ratio // 2
            assert event['first'] == first and int(event['fields']['sample']) == values[slot][pos + 1], (opts, event)
        formats += 1
    print(f'Serial audio matrix matched {formats} formats, {checked} samples and {formats * 2} partial gate event links')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as folder:
        c = Client('--root', folder)
        try:
            wav(c, Path(folder))
            serial(c, Path(folder))
            multichannel(c, Path(folder))
            if '--matrix' in sys.argv:
                matrix(c, Path(folder))
        finally:
            c.close()
