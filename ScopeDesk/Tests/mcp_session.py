"""Integration tests against the built executable. No device or network access."""
from pathlib import Path
from itertools import permutations
import json
import math
import os
import select
import struct
import subprocess
import tempfile
import sys
import time
import wave

BUILD = Path(__file__).resolve().parents[2] / 'build' / 'ScopeDesk'
SERVER = Path(os.environ.get('SCOPEDESK_SERVER', BUILD / 'scopedesk-mcp'))


class Client:
    def __init__(self, *args, executable=SERVER):
        self.process = subprocess.Popen([executable, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE, bufsize=0)
        self.serial = 0
        info = self.rpc('initialize', protocolVersion='2025-11-25', capabilities={},
                        clientInfo={'name': 'integration', 'version': '1'})
        assert info['protocolVersion'] == '2025-11-25'
        self.process.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/initialized"}\n')

    def rpc(self, method, **params):
        self.serial += 1
        request = dict(jsonrpc='2.0', id=self.serial, method=method, params=params)
        self.process.stdin.write(json.dumps(request, ensure_ascii=False).encode('utf-8') + b'\n')
        assert select.select([self.process.stdout], [], [], 20)[0], method
        # Unbuffered pipe. No other requests are in flight.
        data = bytearray()
        while not data.endswith(b'\n'):
            block = os.read(self.process.stdout.fileno(), 64 * 1024)
            assert block, self.process.poll()
            data.extend(block)
        reply = json.loads(data)
        self.last_bytes = len(data)
        assert reply['id'] == self.serial and 'result' in reply, reply
        return reply['result']

    def call(self, tool, error=False, **args):
        reply = self.rpc('tools/call', name='scope_' + tool, arguments=args)
        assert reply['isError'] == error, (tool, args, str(reply)[:500])
        if not error:
            return reply['structuredContent']

    def close(self):
        self.process.stdin.close()
        assert self.process.wait(timeout=10) == 0
        assert not self.process.stdout.read() and not self.process.stderr.read()


def demo():
    c = Client()
    catalog = c.rpc('tools/list')['tools']
    assert len(catalog) == len({t['name'] for t in catalog}) == 24
    assert {'scope_rf', 'scope_iq', 'scope_vsa', 'scope_ddc'} <= {t['name'] for t in catalog}
    assert all(t['inputSchema']['additionalProperties'] is False for t in catalog)
    assert c.call('list')['sources'] == ['demo']
    for source in ['cache', 'shared', 'file']:
        c.call('open', error=True, source=source)
    for params in [dict(count=True), dict(count=2.5), dict(count=0), dict(count=2_000_001),
                   dict(extra=1), dict(amplitudeV=True), dict(frequencyHz=500_000), dict(rateHz=-1)]:
        c.call('open', error=True, source='demo', **params)
    frame = c.call('open', source='demo', count=8192, frequencyHz=15625, first=64)
    fid = frame['frameId']
    assert frame['sourceFirst'] == 64 and frame['clockKnown'] and frame['channels'] == ['A0', 'A1', 'B0', 'B1']
    m = c.call('measure', frameId=fid, channels=['A0'])['measurements']['A0']
    assert math.isclose(m['frequencyHz'], 15625) and math.isclose(m['rms'], 2 ** -0.5)
    compact = c.call('measure', frameId=fid, fields=['rms', 'frequencyHz'])
    assert compact['measurements']['A0'] == {key: m[key] for key in ['frequencyHz', 'rms']}
    scoped = c.call('measure', frameId=fid, fields=['count'], count=15)
    xy = c.call('xy', frameId=fid, channel='A0', other='A1')['xy']
    assert xy['side'] == 32 and 'density' not in xy and 'phaseDegrees' not in xy
    heatmap = c.call('xy', frameId=fid, channel='A0', other='A1', first=123, count=4096, side=16)['xy']
    assert len(heatmap['density']) == 256 and sum(heatmap['density']) == 4096
    assert heatmap['xRange'] == [-1.18, 1.18] and heatmap['maxDensity'] == max(heatmap['density'])
    c.call('xy', error=True, frameId=fid, channel='A0', other='A0')
    assert scoped['measurements']['A0'] == {'count': 15}
    for invalid in [['mean', 'mean'], ['other'], [], 0]:
        c.call('measure', error=True, frameId=fid, fields=invalid)
    hits = c.call('events', frameId=fid, channel='A0', level=0, length=32, pretrigger=8, limit=2)
    assert hits['total'] == 127 and hits['next'] == 2 and hits['matches'][0]['first'] == 56
    args = dict(frameId=fid, mode='raw', first=56, count=32, channels=['A0'])
    block = c.call('samples', **args)
    assert math.isclose(block['startS'], 120e-6) and abs(block['samples']['A0'][8]) < 1e-14
    assert c.call('samples', frameId=fid, mode='raw')['next'] == 1024
    graph = c.call('samples', frameId=fid, bins=128)
    assert graph['envelope']['A0'][0] == [48, -1, 16, 1]
    grouped = c.call('samples', frameId=fid, channels=['A0'], mode='peaks', width=16, count=4099)
    assert grouped['next'] == 4096 and grouped['remaining'] == 3 and len(grouped['peaks']['A0']) == 256
    assert grouped['peaks']['A0'][1][2:] == [16, 1]
    tail = c.call('samples', frameId=fid, mode='peaks', first=4096, count=3, width=16)
    assert tail['count'] == 3 and 'next' not in tail and tail['peaks']['A0'][0][2] == 4098
    c.call('samples', frameId=fid, mode='peaks', bins=3, error=True)
    c.call('samples', frameId=fid, mode='raw', width=3, error=True)
    peak = c.call('spectrum', frameId=fid, channel='A0', binCount=32, firstBin=128)
    band = c.call('spectrum', frameId=fid, channel='A0', lowHz=15_400, highHz=15_800)
    assert band['band']['peak']['bin'] == 128 and math.isclose(band['band']['rms'], 2 ** -0.5)
    assert math.isclose(band['noiseBandwidthHz'], 1.5e6 / 8192) and 'amplitudes' not in band
    for invalid in [dict(lowHz=0), dict(lowHz=1, highHz=3), dict(lowHz=100, highHz=500_100)]:
        c.call('spectrum', frameId=fid, channel='A0', error=True, **invalid)
    assert peak['peaks'][0]['bin'] == 128 and math.isclose(peak['amplitudes'][0], 1)
    page = c.call('spectrum', frameId=fid, channel='A0', binCount=32, firstBin=peak['nextBin'])
    assert page['peaks'] == peak['peaks'] and page['firstBin'] == 160
    different = c.call('spectrum', frameId=fid, channel='A0', maxFFT=1024, window='blackman')
    assert different['fftSize'] == 1024 and different['peaks'][0]['bin'] == 16
    assert sum(c.call('histogram', frameId=fid, channel='A1')['histogram']['counts']) == 8192
    comparison = c.call('compare', frameId=fid, channel='A0', other='A0', maxLag=128)['comparison']
    assert comparison['correlation'] == 1 and comparison['lagSamples'] == 0
    output = c.call('math', frameId=fid, channel='A0', other='A0', op='subtract', first=20, count=1024)
    assert output['sourceFirst'] == 84 and output['channels'] == ['M']
    assert c.call('measure', frameId=output['frameId'])['measurements']['M']['rms'] == 0
    c.call('close', frameId=output['frameId'])
    c.call('measure', error=True, frameId=output['frameId'])
    for tool, args in [('samples', dict(mode='raw', channels=[])), ('samples', dict(first=8192)),
                       ('measure', dict(channels=['B0', 'B0'])), ('histogram', dict(channel='X0')),
                       ('spectrum', dict(channel='A0', removeDC=1)), ('spectrum', dict(channel='B1', firstBin=0)),
                       ('math', dict(op='add', channel='A0')), ('events', dict(channel='A1', level=0, length=0))]:
        c.call(tool, error=True, frameId=fid, **args)
    for _ in range(8):
        item = c.call('open', source='demo', count=32)
    assert fid in item['evicted'] and len(c.call('list')['frames']) == 8
    c.call('samples', error=True, frameId=fid)
    c.close()


def signal_sources():
    c = Client()
    for shape in ('pwm', 'nrz'):
        source = dict(source='demo', shape=shape, rateHz=2_000_000)
        f = c.call('open', **source)
        assert f['metadata']['details']['A0'] == shape
        whole = c.call('samples', frameId=f['frameId'], mode='raw', channels=['A0'], count=4000)['samples']['A0']
        part = c.call('open', **source, first=1553, count=128)
        section = c.call('samples', frameId=part['frameId'], mode='raw', channels=['A0'])['samples']['A0']
        assert whole[1553:1681] == section
        if shape == 'pwm':
            assert set(whole) == {0, 3.3}
            assert min(sum(x > 0 for x in whole[i:i+100]) for i in range(0, 4000, 100)) == 20
        else:
            assert min(whole) < 0 and max(whole) > 3.3
            clean = c.call('open', **source, noiseV=0, amplitudeV=1, offsetV=0, frequencyHz=50000)
            values = c.call('samples', frameId=clean['frameId'], mode='raw', channels=['A0'], count=600)['samples']['A0']
            assert set(values[20::40]) == {-1, 1}
    c.call('open', source='demo', shape='pwm', duty=1, error=True)
    c.call('open', source='demo', shape='nrz', frequencyHz=260000, error=True)
    c.close()


def meters():
    c = Client()
    f = c.call('open', source='demo', frequencyHz=10000, first=137, count=40107, amplitudeV=2, offsetV=3)
    query = dict(frameId=f['frameId'], channel='A0', first=5, count=40001)
    m = c.call('dmm', **query, mode='currentAC', gateS=0.0001, shuntOhms=0.5, relative=0.5, upperLimit=2.3)
    d = m['dmm']
    assert m['sourceFirst'] == 142 and m['unit'] == 'V' and d['unit'] == 'A'
    assert d['plan']['width'] == 100 and d['plan']['remainder'] == 1 and not d['plan']['sharedBoundary']
    assert d['total'] == d['statistics']['count'] == d['alerts'] == 400
    assert d['firstAlert'] == 0 and d['readings'] == [] and 'next' not in d
    assert math.isclose(d['latest']['absolute'], math.sqrt(8))
    assert math.isclose(d['latest']['value'], math.sqrt(8) - 0.5) and d['latest']['status'] == 'above'
    for mode, expected, kwargs in [('dc', 3, {}), ('ac', math.sqrt(2), {}), ('rms', math.sqrt(11), {}),
                                   ('resistance', 2999, dict(testCurrentA=0.001, leadOhms=1)),
                                   ('continuity', 30, dict(testCurrentA=0.1, continuityOhms=40)),
                                   ('dBm', 10 * math.log10(40), dict(loadOhms=50))]:
        item = c.call('dmm', **query, mode=mode, gateSamples=100, **kwargs)['dmm']['latest']
        assert math.isclose(item['value'], expected), (mode, item)
        if mode == 'continuity':
            assert item['continuous']
    options = dict(**query, mode='ratio', other='A1')
    pair = c.call('counter', **options)['counter']
    assert math.isclose(pair['latest']['value'], 10, rel_tol=1e-8)
    assert pair['totalEdges'] == 400 and pair['totalOtherEdges'] == 40
    assert pair['plan']['width'] == 40000 and pair['plan']['sharedBoundary']
    assert pair['readings'] == [] and 'next' not in pair
    rpm = c.call('counter', **query, mode='rpm', pulsesPerRevolution=5)['counter']
    assert math.isclose(rpm['latest']['rpm'], 120000)
    for name, mode in [('dmm', 'rms'), ('counter', 'frequency')]:
        q = dict(**query, mode=mode, gateSamples=100, bins=19)
        if name == 'counter':
            q.update(method='direct', nominalHz=10000, tolerancePPM=1)
        report = c.call(name, **q)[name]
        assert report['total'] == sum(t['count'] for t in report['trend']) == 400 and report['alerts'] == 0
        for off in (0, 125, 252, 399, 400, 401, 3):
            r = c.call(name, **q, limit=11, offset=off, fields=['value'])[name]
            assert r['statistics'] == report['statistics'] and r['trend'] == report['trend']
            assert [v['index'] for v in r['readings']] == list(range(off, min(off + 11, 400)))
            assert r.get('next') == (off + 11 if off + 11 < 400 else None)
            assert set(r['latest']) == {'first', 'count', 'value', 'index', 'status'}
            for row in r['readings']:
                assert row['first'] == 5 + 100 * row['index'] and row['count'] == 100 + (name == 'counter')
                assert math.isclose(row['value'], 10000 if name == 'counter' else math.sqrt(11))
        row = report['latest']
        values = c.call('samples', frameId=query['frameId'], channels=['A0'], mode='raw',
                        first=row['first'], count=row['count'])
        assert values['sourceFirst'] == 137 + row['first'] and values['count'] == row['count']
        empty = c.call(name, **query, gateSamples=50000)[name]
        assert 'latest' not in empty and empty['total'] == 0 and empty['warnings']
        for error in [dict(gateS=1, gateSamples=2), dict(gateS=0), dict(gateSamples=False), dict(mode='spectrum'),
                      dict(fields=['extra']), dict(bins=0), dict(limit=129)]:
            c.call(name, **query, error=True, **error)
    for invalid in [dict(mode='currentDC'), dict(mode='resistance', testCurrentA=0), dict(mode='dBm'),
                    dict(mode='dc', loadOhms=50), dict(fullScale=-1), dict(upperLimit=0, lowerLimit=1)]:
        c.call('dmm', **query, error=True, **invalid)
    for invalid in [dict(mode='ratio'), dict(mode='interval', other='A0'), dict(mode='ratio', other='L2'),
                    dict(mode='period', method='direct'), dict(hysteresis=-1), dict(mode='deviation'),
                    dict(mode='rpm', pulsesPerRevolution=0), dict(otherFalling=True), dict(tolerancePPM=1)]:
        c.call('counter', **query, error=True, **invalid)
    c.close()


def audio_analysis():
    c = Client()
    f = c.call('open', source='demo', shape='audio', first=71, noiseV=0)
    assert f['count'] == 32768 and f['intervalS'] == 1 / 48000
    args = dict(frameId=f['frameId'], channel='A0', first=37, count=25331,
                fullScale=2, harmonics=8, fundamentalHz=999)
    result = c.call('audio', **args)
    a = result['audio']
    assert result['sourceFirst'] == 108 and a['samplesUsed'] == 25331
    assert abs(a['fundamentalHz'] - 1000) < 1e-6 and abs(a['fundamentalRMS'] - 2**-0.5) < 1e-9
    assert abs(a['thdPercent'] - math.hypot(1, .5)) < 1e-6
    assert abs(a['thdnPercent'] - math.sqrt(1.25 / 1.000125)) < 1e-6
    assert abs(a['sinadDB'] + 10 * math.log10(.000125)) < 1e-6
    assert abs(a['dBFS'] + 20 * math.log10(2)) < 1e-6 and abs(a['dBV'] + 10 * math.log10(2)) < 1e-6
    assert len(a['harmonics']) == 7 and abs(a['harmonics'][0]['dBc'] + 40) < 1e-6
    lite = c.call('audio', **args, fields=['thdPercent', 'dBFS'])['audio']
    assert lite['thdPercent'] == a['thdPercent'] and 'harmonics' not in lite and c.last_bytes < 1500
    assert c.call('audio', **args)['audio'] == a and 'spectrum' not in a
    for change in [dict(fundamentalHz=0), dict(lowHz=17000, highHz=8000), dict(highHz=48000),
                   dict(harmonics=33), dict(maxFFT=7), dict(fullScale=-1), dict(fields=['fake'])]:
        c.call('audio', **dict(args, **change), error=True)
    c.call('open', source='demo', shape='audio', frequencyHz=8000, error=True)
    quiet = c.call('open', source='demo', shape='dc', offsetV=1, count=512)
    status = c.call('audio', frameId=quiet['frameId'], channel='A0', fullScale=1)['audio']
    assert 'fundamentalHz' not in status and status['clippedSamples'] == 512 and status['warnings']
    for protocol in ['i2s', 'lj', 'rj', 'tdm']:
        raw = c.call('open', source='demo', protocol=protocol, **({'tone': True} if protocol == 'i2s' else {}))
        selected = [3, 1] if protocol == 'tdm' else [1, 0]
        pcm = c.call('pcm', **raw['decode'], slotIndices=selected)
        assert pcm['channels'] == ['PCM' + str(i) for i in selected] and pcm['unit'] == 'FS'
        assert pcm['count'] == 1024 and math.isclose(pcm['intervalS'], 1 / 48000)
        assert pcm['parentFrameId'] == raw['frameId'] and pcm['parentCount'] == raw['count']
        stride = 4 if protocol == 'tdm' else 2
        assert pcm['eventMap'] == dict(stride=stride, offsets={f'PCM{i}': i for i in selected})
        assert pcm['analysis']['name'] == 'scope_audio'
        a = c.call('audio', **pcm['analysis']['arguments'])['audio']
        assert abs(a['fundamentalHz'] - 750 * (selected[0] + 1)) < .01 and 'dBV' not in a
        assert abs(a['dBFS'] - 20 * math.log10((24000 - selected[0] * 4000) / 32768)) < .01
        # Start mid-word. Stereo can still decode the first right word, while
        # TDM starts at the next frame pulse. Both discard the partial group.
        window = dict(raw['decode'], first=53, count=raw['count'] - 100)
        clipped = c.call('pcm', **window, slotIndices=selected)
        assert clipped['count'] == 1022 and clipped['parentFirst'] == window['first']
        assert clipped['parentCount'] == window['count'] and clipped['eventMap']['stride'] == stride
        pos = 763
        sample = c.call('samples', frameId=clipped['frameId'], mode='raw', first=pos, count=1)
        for slot in selected:
            channel = f'PCM{slot}'
            offset = clipped['eventMap']['offsets'][channel] + pos * stride
            event = c.call('decode', **window, offset=offset, limit=1)['events'][0]
            assert not event['errors'] and event['fields']['slot'] == str(slot)
            assert int(event['fields']['sample']) == sample['samples'][channel][0] * 32768
            first = 34 if protocol == 'rj' else 2
            assert event['first'] == first + ((pos + 1) * stride + slot) * (64 if protocol == 'tdm' else 96)
        c.call('close', frameId=clipped['frameId'])
        if protocol == 'tdm':
            for bad in [[], [True], [1, 1], [4], [1.5], [-1]]:
                c.call('pcm', error=True, **raw['decode'], slotIndices=bad)
            c.call('pcm', error=True, **raw['decode'], nominalRateHz=44100)
            c.call('pcm', error=True, **raw['decode'], offset=1)
            part = c.call('pcm', **raw['decode'], first=256, count=256 * 100, nominalRateHz=48000)
            assert part['count'] == 100 and part['metadata']['details']['inputFirst'] == '258'
            assert c.call('samples', frameId=part['frameId'], mode='raw', count=1)['samples']['PCM0'] == [2352 / 32768]
        c.call('close', frameId=raw['frameId'])
        assert c.call('samples', frameId=pcm['frameId'], count=3, mode='raw')['count'] == 3
        c.call('close', frameId=pcm['frameId'])
    c.close()


def signal_analysis():
    c = Client()
    f = c.call('open', source='demo', shape='pwm', first=3200, count=40200)
    p = dict(frameId=f['frameId'], channel='A0', minDutyPercent=25, maxDutyPercent=75, nominalHz=10000)
    result = c.call('pwm', **p)
    assert result['sourceFirst'] == 3200 and 'next' not in result['pwm']
    summary = result['pwm']
    assert summary['total'] == 400 and summary['matches'] == 400 and not summary['cycles']
    assert summary['dutyPercent']['minimum'] == 20 and summary['dutyPercent']['maximum'] == 80
    assert math.isclose(summary['frequencyHz']['mean'], 1e4) and 0 < summary['issueCount'] < 400
    reduced = c.call('pwm', **p, fields=['dutyPercent'])['pwm']
    assert reduced['dutyPercent'] == summary['dutyPercent'] and 'levels' not in reduced and c.last_bytes < 1536
    for start in (0, 128, 253, 396, 400, 1):
        page = c.call('pwm', **p, offset=start, limit=12)['pwm']
        assert [v['index'] for v in page['cycles']] == list(range(start, min(start + 12, 400)))
        assert page.get('next') == (start + 12 if start + 12 < 400 else None)
        assert page['issueCount'] == summary['issueCount']
    issues = c.call('pwm', **p, bins=32, limit=3, issuesOnly=True)['pwm']
    assert sum(v['cycles'] for v in issues['trend']) == 400
    assert issues['matches'] == summary['issueCount'] == sum(v['issues'] for v in issues['trend'])
    assert all(v['issues'] for v in issues['cycles']) and issues['cycles'][0]['index'] == summary['firstIssue']
    cycle = c.call('pwm', **p, first=601, count=500, limit=1)['pwm']['cycles'][0]
    assert cycle['first'] == 699 and cycle['count'] == 102
    raw = c.call('samples', frameId=f['frameId'], first=cycle['first'], count=cycle['count'],
                 channels=['A0'], mode='raw')
    assert raw['sourceFirst'] == 3899 and raw['samples']['A0'][:2] == [0, 3.3]
    for bad in [dict(offset=-1), dict(limit=129), dict(minDutyPercent=70, maxDutyPercent=69),
                dict(hysteresis=-1), dict(activeLow=1), dict(nominalHz=None), dict(tolerancePercent=5),
                dict(threshold=4), dict(bins=0), dict(fields=['eye'])]:
        c.call('pwm', frameId=f['frameId'], channel='A0', error=True, **bad)
    f = c.call('open', source='demo', shape='nrz', first=110, count=35000)
    q = dict(frameId=f['frameId'], channel='A0', first=101)
    default = c.call('integrity', **q)
    assert default['sourceFirst'] == 211 and default['count'] == 34899
    stats = default['integrity']
    assert 'eyeDensity' not in stats and stats['eye']['maskHits'] == 0 and stats['eye']['automatic']
    assert abs(stats['eye']['bitRateHz'] - 25000) < 5 and stats['eye']['eyeHeight'] > 3
    assert stats['rising']['durationSamples']['count'] > 100 and stats['falling']['durationS']['sigma'] > 0
    reduced = c.call('integrity', **q, fields=['overshootPercent', 'undershootPercent'])['integrity']
    assert 'eye' not in reduced and reduced['overshootPercent'] == stats['overshootPercent']
    assert c.last_bytes < 1024
    assert 'timing' not in stats
    trace = c.call('integrity', **q, fields=['timing'], bins=16)['integrity']['timing']
    assert trace['total'] == stats['crossings'] == sum(t['tieUI']['count'] for t in trace['trend'])
    assert trace['worst'] in [t['worst'] for t in trace['trend']]
    assert trace['events'] == [] and 'next' not in trace
    assert trace['risingUI']['count'] + trace['fallingUI']['count'] == trace['total']
    for start in (0, 8, 126, trace['total'] - 1, trace['total'], 0):
        response = c.call('integrity', **q, eventType='tie', bins=16, offset=start, limit=5)['integrity']
        assert response['eye']['violations'] == [] and 'next' not in response['eye']
        timing = response['timing']
        assert timing['worst'] == trace['worst'] and timing['trend'] == trace['trend']
        assert [e['index'] for e in timing['events']] == list(range(start, min(start + 5, trace['total'])))
        assert timing.get('next') == (start + 5 if start + 5 < trace['total'] else None)
    event = trace['worst']
    raw = c.call('samples', frameId=q['frameId'], channels=['A0'], first=event['first'], count=event['count'],
                 mode='raw')['samples']['A0']
    assert len(raw) == 2 and (raw[1] > raw[0]) == event['rising']
    level = (stats['levels']['low'] + stats['levels']['high']) * 0.5
    assert math.isclose(event['first'] + (level - raw[0]) / (raw[1] - raw[0]), event['crossingSample'])
    assert math.isclose(event['tieSamples'], event['crossingSample'] - event['referenceSample'])
    assert math.isclose(event['tieS'], event['tieUI'] * stats['eye']['uiS'])
    assert c.call('integrity', **q)['integrity'] == stats
    density = c.call('integrity', **q, uiSamples=40, low=0, high=3.3, side=16)['integrity']['eyeDensity']
    assert density['width'] == 32 and density['height'] == 16 and sum(density['density']) == 2 * 34899
    assert len(density['density']) == 512 and density['subdivisions'] == 1
    test = dict(**q, maskWidthUI=1, maskHeight=0.85, bitRateHz=25000)
    mask = c.call('integrity', **test)['integrity']['eye']
    assert not mask['automatic'] and mask['maskEvents'] > 128 and mask['maskHits'] > mask['maskEvents']
    assert mask['violations'] == [] and 'next' not in mask
    for start in (0, 102, 126, 0, mask['maskEvents'] - 1):
        eye = c.call('integrity', **test, offset=start, limit=4)['integrity']['eye']
        assert eye['offset'] == start and eye.get('next') == (start + 4 if start + 4 < mask['maskEvents'] else None)
        v = eye['violations'][0]
        assert v['first'] >= q['first'] and v['count'] >= 1
        if start == 0:
            assert v['first'] == mask['firstMaskSample']
        samples = c.call('samples', frameId=f['frameId'], channels=['A0'], first=v['first'],
                         count=v['count'], mode='raw')['samples']['A0']
        assert min(samples) == v['minimum'] and max(samples) == v['maximum']
    insufficient = c.call('integrity', **q, count=50)['integrity']
    assert 'eye' not in insufficient and insufficient['warnings']
    for bad in [dict(uiSamples=10, bitRateHz=100), dict(maskWidthUI=0), dict(maskHeight=1.1),
                dict(uiSamples=0), dict(low=0), dict(low=3, high=0), dict(side=65),
                dict(limit=1, fields=['swing']), dict(fields=['threshold']), dict(bins=1),
                dict(eventType='tie', bins=257), dict(eventType='tie', fields=['eye']),
                dict(eventType='mask', fields=['timing']), dict(eventType='bad')]:
        c.call('integrity', **q, error=True, **bad)
    c.close()


def extended_logic(c, frame, scan):
    """Replay the detector's actual arguments, including lower-layer candidates."""
    fid, protocol = frame['frameId'], frame['decode']['protocol']
    candidates = {item['protocol']: item for item in scan['candidates']}
    for name, item in candidates.items():
        args = item['decode']
        assert args['frameId'] == fid and args['protocol'] == name and 'channels' not in args
        replay = c.call('decode', **args, limit=0)
        assert replay['total'] == item['total'] and replay['errorCount'] == item['errorCount'], (item, replay)
    layers = {'swo': {'uart'}, 'spiflash': {'spi'}, 'i2creg': {'i2c'},
              'smbus': {'i2c'}, 'pmbus': {'i2c', 'smbus'}}
    assert layers.get(protocol, set()).issubset(candidates), candidates

    def decode(error=False, **overrides):
        return c.call('decode', error=error, **{**frame['decode'], **overrides})

    page = decode(limit=32)
    events, info = page['events'], page['details']
    assert events == c.call('decode', **candidates[protocol]['decode'], limit=32)['events']
    assert events == c.call('decode', frameId=fid, protocol=protocol, limit=32)['events']
    assert page['channels'] == frame['channels']
    decode(error=True, data='absent')
    decode(error=True, parity='odd')
    if protocol != 'swo':
        decode(error=True, clock='A0')
        decode(error=True, baud=1_000_000)
    if protocol == 'swd':
        assert info['turnaround'] == '1' and info['validFrames'] == '4'
        assert events[3]['fields']['register'] == 'DPIDR' and events[3]['fields']['data'] == '0x2BA01477'
        assert events[-1]['fields']['resultRegister'] == 'IDR'
        assert decode(turnaround=4, limit=0)['details']['turnaround'] == '4'
        for value in (0, 5, True, 1.5):
            decode(error=True, turnaround=value)
        decode(error=True, secondary='B0')
        for other in ('jtag', 'spiflash'):
            c.call('decode', frameId=fid, protocol=other, error=True)
    elif protocol == 'swo':
        assert info['encoding'] == 'nrz' and info['text0'] == 'ScopeDesk SWO\r\n' and page['baud'] == 1_000_000
        assert events[1]['fields']['text'] == 'S' and events[-1]['fields']['deltaTicks'] == '201'
        assert decode(baud=1_000_000)['details']['baudSource'] == 'specified'
        assert decode(swoEncoding='manchester', baud=1_000_000, limit=0)['details']['encoding'] == 'manchester'
        for bad in [dict(clock='A1'), dict(swoEncoding='invalid'), dict(baud=0),
                    dict(swoEncoding='manchester', baud=2_000_000), dict(turnaround=1)]:
            decode(error=True, **bad)
    elif protocol == 'jtag':
        assert [e['kind'] for e in events] == ['reset', 'dr', 'ir', 'dr']
        assert events[1]['fields']['idcode'] == '0x03822093' and events[2]['fields']['tdi'] == '0x3F'
        for bad in [dict(secondary='B1'), dict(select='A1'), dict(secondary='B2'),
                    dict(spiMode=0), dict(turnaround=1), dict(activeHigh=True)]:
            decode(error=True, **bad)
    elif protocol == 'spiflash':
        assert events[0]['bytes'] == [0xEF, 0x40, 0x18] and info['miso'] == 'observed'
        assert bytes(events[2]['bytes']) == b'ScopeDesk' and events[2]['fields']['address'] == '0x001230'
        assert events[3]['fields']['signature'] == 'SFDP'
        assert decode(addressBytes=4, limit=0)['details']['initialAddressBytes'] == '4'
        assert decode(spiMode=3, limit=0)['details']['mode'] == '3'
        for bad in [dict(select='B0'), dict(secondary='A0'), dict(addressBytes=2), dict(addressBytes=5),
                    dict(spiMode=1), dict(spiMode=2), dict(lsbFirst=True), dict(wordBits=16)]:
            decode(error=True, **bad)
        # A fourth physical frame pin must not silently turn a three-pin scan into duplex.
        pins = ['A0', 'A1', 'B1']
        restricted = c.call('detect', frameId=fid, channels=pins, threshold=1.5, hysteresis=0.05,
                            first=0, count=frame['count'])
        one_way = next(x['decode'] for x in restricted['candidates'] if x['protocol'] == 'spiflash')
        assert 'secondary' not in one_way and one_way['select'] == 'B1'
        assert one_way['threshold'] == 1.5 and one_way['hysteresis'] == 0.05
        assert one_way['first'] == 0 and one_way['count'] == frame['count']
        result = c.call('decode', **one_way)
        assert result['channels'] == pins and result['details']['miso'] == 'unavailable'
        assert all(not e['bytes'] for e in result['events'])
    elif protocol == 'i2creg':
        assert info['pairedReads'] == '3' and events[1]['fields']['link'] == 'repeatedStart'
        assert events[2]['fields']['ambiguity'] == 'separatePointer' and events[1]['bytes'] == [0x12, 0x34]
        assert decode(dataLittleEndian=True)['events'][1]['fields']['raw'] == '0x3412'
        wide = decode(registerBytes=2, registerLittleEndian=True)['events'][0]
        assert wide['fields']['register'] == '0x1210' and wide['bytes'] == [0x34]
        for bad in [dict(registerBytes=0), dict(registerBytes=5), dict(registerLittleEndian=1),
                    dict(dataLittleEndian='yes'), dict(pec='auto'), dict(addressBytes=3)]:
            decode(error=True, **bad)
    elif protocol == 'smbus':
        assert info['crcMatched'] == '8' and events[0]['kind'] == 'quick'
        assert events[3]['fields']['pec'] == '0xD8' and events[3]['fields']['raw'] == '0x868C'
        assert events[5]['kind'] == 'processCall' and events[-1]['kind'] == 'blockProcessCall'
        assert decode(pec='required')['errorCount'] == 0
        assert decode(pec='off')['details']['crcMatched'] == '0'
        for bad in [dict(pec=True), dict(pec='bad'), dict(pmbusLinear=True), dict(pmbusVoutExponent=-8)]:
            decode(error=True, **bad)
    elif protocol == 'pmbus':
        assert info['engineeringValues'] == '4' and info['knownCommands'] == '11'
        assert events[2]['fields']['formatSource'] == 'VOUT_MODE' and events[4]['fields']['formatSource'] == 'QUERY'
        assert [e['fields']['engineeringValue'] for e in events if 'engineeringValue' in e['fields']] == [
            '1.25', '3.25', '25.5', '12.0']
        assert events[9]['fields']['flags'] == 'TEMPERATURE,VOUT' and events[-1]['fields']['text'] == 'LAB'
        # Select just one command, removing the captured format/page context.
        def isolated(i, **settings):
            event = events[i]
            return decode(first=event['first'] - 1, count=event['count'] + 1, **settings)['events'][0]['fields']
        assert isolated(2)['ambiguity'] == 'needVoutMode'
        assert isolated(2, pmbusVoutExponent=-8)['engineeringValue'] == '2.5'
        assert isolated(4)['ambiguity'] == 'needNumericFormat'
        assert isolated(4, pmbusLinear=True)['engineeringValue'] == '3.25'
        assert decode(pec='required', offset=6, limit=1)['events'] == [events[6]]
        for bad in [dict(pec='bad'), dict(pmbusLinear=1), dict(pmbusVoutExponent=-17),
                    dict(pmbusVoutExponent=16), dict(registerBytes=1)]:
            decode(error=True, **bad)


def logic():
    c = Client()
    cases = dict(uart=16, rs232=17, i2c=19, spi=18, can=2, canfd=2, lin=2, modbus=2,
                 onewire=32, i2s=16, dmx512=513, nec=2, ws2812=4, usbls=15, usbfs=15, usbpd=8)
    extended = dict(swd=7, swo=20, jtag=4, spiflash=4, i2creg=4, smbus=9, pmbus=11)
    cases.update(extended)
    cases.update(flexray=3, mil1553=8, arinc429=4, lj=2048, rj=2048, tdm=4096)
    catalog = {t['name']: t['inputSchema']['properties'] for t in c.rpc('tools/list')['tools']}
    for tool in ('scope_open', 'scope_decode'):
        assert set(catalog[tool]['protocol']['enum']) == set(cases)
    decoder = catalog['scope_decode']
    for key, low, high in [('turnaround', 1, 4), ('addressBytes', 3, 4), ('registerBytes', 1, 4),
                           ('pmbusVoutExponent', -16, 15)]:
        assert decoder[key] == dict(type='integer', minimum=low, maximum=high)
    assert set(decoder['swoEncoding']['enum']) == {'nrz', 'manchester'}
    assert set(decoder['pec']['enum']) == {'auto', 'required', 'off'}
    for key in ('registerLittleEndian', 'dataLittleEndian', 'pmbusLinear'):
        assert decoder[key]['type'] == 'boolean'
    c.call('open', source='demo', protocol='spi', frequencyHz=80, error=True)
    c.call('open', source='demo', protocol='unknown', error=True)
    for protocol, expected in cases.items():
        frame = c.call('open', source='demo', protocol=protocol)
        fid = frame['frameId']
        scan = c.call('detect', frameId=fid)
        assert scan['protocol'] == protocol and scan['scanCount'] == frame['count'], scan
        best = scan['candidates'][0]
        assert best['decode']['frameId'] == fid and best['confidence'] > 0.7, best
        # The frame has a fixed wiring order. Filtering a channel set in a
        # different order must not change the sampled words or pin roles.
        if len(frame['channels']) > 1:
            reference = c.call('decode', **frame['decode'], limit=128)
            for pins in permutations(frame['channels']):
                trial = c.call('detect', frameId=fid, channels=list(pins))
                assert trial['protocol'] == protocol, (protocol, pins)
                mapping = trial['candidates'][0]['decode']
                replay = c.call('decode', **mapping, limit=128)
                assert replay['events'] == reference['events'], (protocol, pins, mapping)
        if protocol == 'spi':
            assert best['evidence']['ambiguity'] == 'spiDataDirection'
            words = [e['fields'] for e in reference['events'] if e['kind'] == 'word']
            assert [int(w['mosi'], 16) for w in words[:4]] == [0x8A, 0, 0, 0]
            assert [int(w['miso'], 16) for w in words[:4]] == [0, 0x41, 0x40, 0x17]
            assert [int(w['miso'], 16) for w in words[-2:]] == [0xA5, 0x5A]
            swap = best['alternativeDecode']
            assert swap['data'] == best['decode']['secondary'] and swap['secondary'] == best['decode']['data']
            alternate = c.call('decode', **swap, limit=128)
            assert len(alternate['events']) == len(reference['events'])
            for event, reverse in zip(reference['events'], alternate['events']):
                assert event['first'] == reverse['first'] and event['count'] == reverse['count']
                if event['kind'] == 'word':
                    assert event['fields']['mosi'] == reverse['fields']['miso']
                    assert event['fields']['miso'] == reverse['fields']['mosi']
        elif protocol == 'arinc429':
            assert best['evidence']['ambiguity'] == 'polarity'
            alternate = c.call('decode', **best['alternativeDecode'], limit=1)
            assert alternate['events'][0]['fields']['label'] == '365' and alternate['errorCount'] == 0
        else:
            assert 'alternativeDecode' not in best
        summary = c.call('decode', **best['decode'], limit=0)
        assert summary['total'] == expected and 'next' not in summary and summary['events'] == []
        assert c.last_bytes < 4096, c.last_bytes
        page = c.call('decode', **frame['decode'], limit=1)
        assert page['protocol'] == protocol and page['total'] == expected and page['errorCount'] == 0, page
        assert len(page['events']) == 1 and page.get('next') == (1 if expected > 1 else None)
        event = page['events'][0]
        assert event['count'] > 0 and event['errors'] == []
        block = c.call('samples', frameId=fid, first=event['first'], count=event['count'], bins=16)
        assert block['sourceFirst'] == event['first'] and block['count'] == event['count']
        tail = c.call('decode', **best['decode'], offset=expected - 1, limit=2)
        assert tail['total'] == expected and len(tail['events']) == 1 and 'next' not in tail
        assert c.call('decode', **frame['decode'], offset=expected)['events'] == []
        if protocol == 'canfd':
            assert page['baud'] == 500000 and page['dataBaud'] == 2000000
            assert page['details']['crcMatched'] == '2' and tail['events'][0]['fields']['brs'] == '1'
            explicit = c.call('decode', **frame['decode'], baud=500000, dataBaud=2000000, first=8)
            assert explicit['events'][0]['first'] == event['first']
        if protocol == 'flexray':
            assert page['baud'] == 10000000 and page['details']['crcMatched'] == '3'
            assert event['fields']['frameID'] == '2' and event['bytes'] == [16, 32, 48, 64]
            assert page['details']['channelA'] == '2' and page['details']['channelB'] == '1'
        if protocol == 'arinc429':
            assert event['fields']['label'] == '012' and event['bytes'] == [10, 21, 141, 228]
            assert page['details']['input'] == 'pulsePair'
            scanned = c.call('detect', frameId=fid, inverted=True)['candidates'][0]
            assert c.call('decode', **scanned['alternativeDecode'], limit=1)['events'][0] == event
        if protocol == 'mil1553':
            assert page['details']['validFrames'] == '2' and event['kind'] == 'command'
            assert event['bytes'] == [0x18, 0x42] and tail['events'][0]['bytes'] == [0x80, 0x01]
        if protocol in ('arinc429', 'mil1553', 'flexray'):
            c.call('decode', **frame['decode'], baud=998, error=True)
        if protocol in ('i2s', 'lj', 'rj', 'tdm'):
            assert event['fields']['slot'] == '0' and event['fields']['bits'] == '16'
            if protocol != 'i2s':
                assert float(page['details']['sampleRateHz']) == 48000
                assert int(tail['events'][0]['fields']['frame']) == 1023
                assert int(page['details']['frames']) == 1024
            if protocol == 'tdm':
                assert best['evidence']['ambiguity'] == 'slotLayout'
                assert '4x16' in best['evidence']['possibleLayouts']
                auto = c.call('decode', frameId=fid, protocol=protocol)
                assert auto['total'] == 0 and auto['details']['reason'] == 'ambiguousTDMSlots'
                c.call('decode', **dict(frame['decode'], bitDelay=32), error=True)
            else:
                c.call('decode', **dict(frame['decode'], bitDelay=2), error=True)
            c.call('decode', **dict(frame['decode'], wordBits=17), error=True)
            c.call('decode', **dict(frame['decode'], slotBits=8, wordBits=16), error=True)
        if protocol == 'dmx512':
            assert tail['events'][0]['fields']['slot'] == '512'
            middle = c.call('decode', **frame['decode'], offset=232, limit=128)
            assert middle['next'] == 360 and len(middle['events']) == 128
        if protocol in ('usbls', 'usbfs'):
            assert best['decode']['data'] == 'A0' and best['decode']['secondary'] == 'A1'
            setup = c.call('decode', frameId=fid, protocol=protocol, offset=2, limit=1)['events'][0]
            assert setup['fields']['request'] == 'GET_DESCRIPTOR' and setup['fields']['wLength'] == '8'
            c.call('decode', frameId=fid, protocol=protocol, secondary='A0', error=True)
        if protocol == 'usbpd':
            assert page['details']['completedNegotiations'] == '1' and page['details']['crcMatched'] == '8'
            assert event['fields']['message'] == 'Source_Capabilities'
            request = c.call('decode', frameId=fid, protocol=protocol, offset=2, limit=1)['events'][0]
            assert request['fields']['voltageMV'] == '9000' and request['fields']['operatingCurrentMA'] == '2000'
        if protocol in extended:
            extended_logic(c, frame, scan)
        if protocol == 'uart':
            assert event['bytes'] == [83] and page['baud'] == 115200
            for bad in [dict(limit=129), dict(baud=0), dict(data='bad'), dict(rateHz=1000),
                        dict(clock='A1'), dict(spiMode=1), dict(dataBaud=921600), dict(hysteresis=-1)]:
                c.call('decode', frameId=fid, protocol='uart', error=True, **bad)
            c.call('detect', frameId=fid, channels=['A1'], error=True)
            c.call('decode', frameId=fid, protocol='spi', data='A0', clock='A0', error=True)
            assert c.call('decode', **frame['decode'], threshold=4.0)['total'] == 0
        c.call('close', frameId=fid)
        c.call('decode', error=True, **frame['decode'])
    tone = c.call('open', source='demo', protocol='i2s', tone=True)
    event = c.call('decode', **tone['decode'], offset=2, limit=1)
    assert event['total'] == 2048 and event['events'][0]['fields']['sample'] == '2352'
    assert event['details']['slotBits'] == '24' and event['errorCount'] == 0
    c.call('open', source='demo', protocol='uart', tone=True, error=True)
    plain = c.call('open', source='demo')
    assert 'protocol' not in c.call('detect', frameId=plain['frameId'])
    c.close()


def averaging():
    c = Client()
    ids = [c.call('open', source='demo', noiseV=.2, seed=i, count=4096)['frameId'] for i in range(4)]
    averaged = c.call('average', frameIds=ids)
    assert averaged['parentFrameIds'] == ids and averaged['metadata']['details']['averages'] == '4'
    def values(fid):
        return c.call('samples', frameId=fid, first=10, channels=['A0'], count=16, mode='raw')['samples']['A0']
    inputs = [values(fid) for fid in ids]
    assert inputs[0] != inputs[1]
    for got, points in zip(values(averaged['frameId']), zip(*inputs)):
        assert math.isclose(got, sum(points)/4, abs_tol=1e-14)
    other = c.call('open', source='demo', count=4)['frameId']
    for bad in ([], ids[:1], [ids[0], ids[0]], [ids[0], other], [ids[0], 'notfound']):
        c.call('average', frameIds=bad, error=True)
    c.close()


def reference():
    c = Client()
    baseline = c.call('open', source='demo', count=2048, first=120, frequencyHz=15625)['frameId']
    shifted = c.call('open', source='demo', count=2048, first=100, frequencyHz=15625, offsetV=.25)['frameId']
    pair = dict(frameId=shifted, channel='A0', first=40, count=512,
                otherFrameId=baseline, other='A0', otherFirst=20)
    diff = c.call('compare', **pair, maxLag=32)
    assert diff['sourceFirst'] == diff['otherSourceFirst'] == 140 and diff['otherFrameId'] == baseline
    assert diff['comparison']['lagSamples'] == 0 and math.isclose(diff['comparison']['rmsDifference'], .25)
    delayed = c.call('compare', **dict(pair, otherFirst=13), maxLag=12)
    assert delayed['comparison']['lagSamples'] == 7
    delta = c.call('math', **pair, op='subtract')
    assert delta['parentFrameId'] == shifted and delta['otherFrameId'] == baseline
    assert delta['metadata']['details']['otherSourceFirst'] == '140'
    stats = c.call('measure', frameId=delta['frameId'], fields=['mean', 'peakToPeak'])['measurements']['M']
    assert math.isclose(stats['mean'], .25) and stats['peakToPeak'] < 1e-14
    rate = c.call('open', source='demo', rateHz=2e6)['frameId']
    squared = c.call('math', frameId=baseline, channel='A0', op='multiply', other='A0')['frameId']
    for change in [dict(otherFrameId=rate), dict(otherFrameId=squared, other='M'),
                   dict(otherFirst=2000), dict(other='bad'), dict(otherFrameId='unknown')]:
        bad = dict(pair, **change)
        c.call('compare', **bad, error=True)
        c.call('math', **bad, op='subtract', error=True)
    c.call('math', frameId=baseline, channel='A0', otherFrameId=rate, op='invert', error=True)
    c.call('close', frameId=baseline)
    c.call('compare', **pair, error=True)
    assert c.call('samples', frameId=delta['frameId'], mode='raw', count=2)['count'] == 2
    c.close()


def files(root):
    path = root / 'Ω-wave.csv'
    path.write_text('time_s,A0,B0\n0,0.1,2\n0.1,0,3\n')
    (root / 'link.csv').symlink_to(path)
    (root / 'hidden.txt').write_bytes(b'unrelated')
    (root / 'bad.json').write_text('not a waveform')
    (root / '.hidden.csv').write_bytes(path.read_bytes())
    os.mkfifo(root / 'pipe.raw')
    (root / 'nested').mkdir()
    (root / 'adc.raw').write_bytes(struct.pack('<512H', *range(512)))
    subprocess.run([BUILD / 'test-Snapshot', root / 'signal.scope'], check=True, stdout=subprocess.DEVNULL)
    c = Client('--root', root, '--mirror-text')
    names = ['adc.raw', 'bad.json', 'signal.scope', 'Ω-wave.csv']
    assert c.call('list')['files'] == names == c.call('list')['files']
    with wave.open(str(root / 'eight.wav'), 'wb') as audio:
        audio.setparams((8, 2, 48000, 0, 'NONE', 'NONE'))
        audio.writeframes(struct.pack('<8h', -32768, 0, 2048, 16384, 7, 8, 9, 32767) * 2048)
    assert 'eight.wav' in c.call('list')['files']
    audio = c.call('open', source='file', file='eight.wav', first=32, count=1024)
    pcm = ['PCM' + str(i) for i in range(8)]
    assert audio['channels'] == pcm and audio['unit'] == 'FS' and audio['startS'] == 32 / 48000
    chunk = c.call('samples', frameId=audio['frameId'], mode='raw', channels=pcm)
    assert chunk['next'] == 512 and chunk['samples']['PCM7'] == [32767 / 32768] * 512
    assert c.call('measure', frameId=audio['frameId'], channels=pcm)['measurements']['PCM0']['mean'] == -1
    c.call('detect', frameId=audio['frameId'], channels=pcm, error=True)
    c.call('dmm', frameId=audio['frameId'], channel='PCM0', mode='dBV', error=True)
    c.call('open', source='file', file='eight.wav', raw=True, error=True)
    c.call('open', source='file', file='eight.wav', record=2, error=True)
    c.call('close', frameId=audio['frameId'])
    for file in ['link.csv', 'hidden.txt', 'bad.json', '.hidden.csv', 'pipe.raw', '../Ω-wave.csv', 'nested/Ω-wave.csv',
                 '../x.csv', str(path), 'x\x00.csv', 'nonexistent.json']:
        c.call('open', error=True, source='file', file=file)
    item = c.call('open', source='file', file=path.name)
    path.write_text('changed')
    values = c.call('samples', frameId=item['frameId'], mode='raw')['samples']
    assert values == {'A0': [0.1, 0], 'B0': [2, 3]}
    untimed = c.call('open', source='file', file='adc.raw', first=22, count=100)
    uid = untimed['frameId']
    assert untimed['unit'] == 'word' and not untimed['clockKnown'] and untimed['sourceFirst'] == 22
    assert 'intervalS' not in untimed
    c.call('detect', frameId=uid, error=True)
    c.call('decode', frameId=uid, protocol='uart', error=True)
    logical = c.call('decode', frameId=uid, protocol='uart', rateHz=1000000, baud=19200)
    assert logical['suppliedRate'] and not logical['clockKnown'] and 'intervalS' not in logical
    metrics = c.call('measure', frameId=uid)['measurements']['DMA']
    assert metrics['minimum'] == 22 and metrics['maximum'] == 121 and 'area' not in metrics
    c.call('spectrum', error=True, frameId=uid, channel='DMA')
    c.call('audio', error=True, frameId=uid, channel='DMA')
    (root / 'rect.raw').write_bytes(struct.pack('<512H', *((i // 8) % 2 for i in range(512))))
    rect = c.call('open', source='file', file='rect.raw')['frameId']
    for name in ('dmm', 'counter'):
        c.call(name, frameId=rect, channel='DMA', gateS=0.001, error=True)
    count = c.call('counter', frameId=rect, channel='DMA')['counter']
    assert count['latest']['value'] == 1 / 16 and count['unit'] == 'cycles/sample'
    assert 'frequencyHz' not in count['latest'] and 'periodS' not in count['latest']
    assert c.call('dmm', frameId=rect, channel='DMA')['dmm']['unit'] == 'word'
    c.call('dmm', frameId=rect, channel='DMA', mode='currentDC', shuntOhms=0.1, error=True)
    c.call('counter', frameId=rect, channel='DMA', mode='rpm', error=True)
    pwm = c.call('pwm', frameId=rect, channel='DMA', limit=1)['pwm']
    assert pwm['periodSamples']['mean'] == 16 and pwm['cycles'][0]['dutyPercent'] == 50
    assert 'frequencyHz' not in pwm and 'periodS' not in pwm['cycles'][0]
    eye = c.call('integrity', frameId=rect, channel='DMA', uiSamples=8)['integrity']['eye']
    assert 'bitRateHz' not in eye and 'tieS' not in eye and eye['uiSamples'] == 8
    c.call('integrity', frameId=rect, channel='DMA', bitRateHz=1000, error=True)
    c.call('pwm', frameId=rect, channel='DMA', nominalHz=1000, error=True)
    c.call('math', error=True, frameId=uid, channel='DMA', op='derivative')
    (root / 'long.raw').write_bytes(struct.pack('<2048H', *range(2048)))
    tail = c.call('open', source='file', file='long.raw', first=2040)
    assert tail['count'] == 8 and not tail['clockKnown']
    assert c.call('samples', frameId=tail['frameId'], mode='raw')['samples']['DMA'] == list(range(2040, 2048))
    grouped = c.call('open', source='file', file='long.raw', first=400, count=800, lanes=True)
    assert grouped['count'] == 200 and grouped['sourceFirst'] == 100 and not grouped['clockKnown']
    assert grouped['metadata']['details']['layout'] == 'stride4'
    assert grouped['channels'] == ['L0', 'L1', 'L2', 'L3']
    samples = c.call('samples', frameId=grouped['frameId'], mode='raw', channels=['L2'], first=2, count=3)
    assert samples['sourceFirst'] == 102 and samples['samples'] == {'L2': [410, 414, 418]}
    summary = c.call('measure', frameId=grouped['frameId'], fields=['mean'])
    assert summary['measurements']['L1']['mean'] == 799
    difference = c.call('compare', frameId=uid, channel='DMA', otherFrameId=grouped['frameId'],
                        other='L0', count=64, maxLag=2)['comparison']
    assert 'lagS' not in difference and math.isclose(difference['correlation'], 1)
    c.call('compare', frameId=uid, channel='DMA', otherFrameId=item['frameId'], other='B0', error=True)
    c.call('open', source='file', file='long.raw', first=5, count=100, lanes=True, error=True)
    c.call('open', source='file', file='signal.scope', lanes=True, error=True)
    generated = c.call('open', source='file', file='signal.scope', first=2)
    assert generated['sourceFirst'] == 75 and generated['count'] == 8190
    reply = c.rpc('tools/call', name='scope_samples', arguments={'mode': 'raw', 'frameId': generated['frameId']})
    assert json.loads(reply['content'][0]['text']) == reply['structuredContent']

    # Bare .raw files never imply an encoding. A separately verified host
    # report describes the signed ADC codes and the hardware slot explicitly.
    report = dict(card='B', registryID='0xab', record=2, slotStartBytes=262144,
                  observedBytes=4096, transferLimit=4096, verified=True, transferVerified=True,
                  internalPatternVerified=False, normalADC=True, signed10Aligned=True, distinctWords=1024,
                  rawWords16=[(i % 1024) << 6 for i in range(2048)])
    adc = root / 'adc.json'
    adc.write_text(json.dumps(report))
    page = dict(source='file', file=adc.name, first=508, count=12)
    codes = c.call('open', **page, lanes=True)
    assert codes['unit'] == 'code' and codes['sourceFirst'] == 127 and not codes['clockKnown']
    fields = codes['metadata']['details']
    assert fields['dmaRecord'] == '2' and fields['slotStartBytes'] == '262144' and fields['card'] == 'B'
    assert fields['encoding'] == 'signed10' and fields['wireEncoding'] == 'signed10Left'
    assert c.call('samples', frameId=codes['frameId'], mode='raw')['samples'] == {
        f'L{i}': [508 + i, -512 + i, -508 + i] for i in range(4)}
    words = c.call('open', **page, raw=True)
    assert words['unit'] == 'word' and words['metadata']['details']['encoding'] == 'uint16LE'
    assert c.call('samples', frameId=words['frameId'], mode='raw')['samples']['DMA'] == report['rawWords16'][508:520]
    for change in [dict(transferVerified=False), dict(normalADC=False), dict(testEncoding='signed10Left'),
                   dict(rawWords16=[0] * 2048, distinctWords=1), dict(rawWords16=report['rawWords16'][:-1] + [1])]:
        adc.write_text(json.dumps(dict(report, **change)))
        c.call('open', **page, error=True, raw=True)
    # A full transfer spans three raw pages, even when deinterleaved.
    codes = [(i % 1024) - 512 for i in range(8320)]
    wire = [(i & 1023) << 6 for i in codes]
    report.update(observedBytes=16640, transferLimit=16640, slotOffsetBytes=1920, changedWords64=2080,
                  descriptorBytes=65536, inputBufferBytes=65536, rawWords16=wire)
    adc.write_text(json.dumps(report))
    (root / 'window.raw').write_bytes(struct.pack('<8320H', *wire))
    for file, expected in [(adc.name, {f'L{i}': codes[i::4] for i in range(4)}), ('window.raw', {'DMA': wire})]:
        window = c.call('open', source='file', file=file, lanes=len(expected) > 1)
        assert window['count'] == 8320 // len(expected) and not window['clockKnown']
        details = window['metadata']['details']
        if file == adc.name:
            assert details['slotOffsetBytes'] == '1920' and details['windowStartBytes'] == '264064'
            assert details['dmaRecord'] == '2' and window['unit'] == 'code'
        else:
            assert 'windowStartBytes' not in details and window['unit'] == 'word'
        # Exercise the same wire data as signed ADC lanes and raw words.
        # Neither representation has a measured time base or voltage scale.
        for channel, values in expected.items():
            args = dict(frameId=window['frameId'], channel=channel)
            meter = c.call('dmm', mode='ac', **args)['dmm']
            assert meter['unit'] == window['unit']
            mean = sum(values) / len(values)
            ac = math.sqrt(sum((x - mean) ** 2 for x in values) / len(values))
            rms = math.sqrt(sum(x * x for x in values) / len(values))
            for key, target in [('dc', mean), ('acRMS', ac), ('value', ac), ('rms', rms),
                                ('peakToPeak', max(values) - min(values))]:
                assert math.isclose(meter['latest'][key], target, abs_tol=1e-10), (channel, key, target)
            threshold = (min(values) + max(values)) // 2 + .25
            edges = sum(x < threshold < y for x, y in zip(values, values[1:]))
            timer = c.call('counter', method='direct', threshold=threshold, hysteresis=0, **args)['counter']
            assert timer['unit'] == 'cycles/sample' and timer['latest']['edges'] == timer['totalEdges'] == edges
            assert math.isclose(timer['latest']['value'], edges / (len(values) - 1))
            assert 'frequencyHz' not in timer['latest'] and 'directHz' not in timer['latest']
            c.call('counter', mode='rpm', error=True, **args)
            c.call('dmm', mode='currentDC', shuntOhms=1, error=True, **args)
            c.call('audio', error=True, **args)
        first = 0
        for n in (4096, 4096, 128):
            chunk = c.call('samples', frameId=window['frameId'], mode='raw', first=first)
            end = first + n // len(expected)
            assert chunk['sourceFirst'] == first and chunk['count'] == end - first
            assert chunk['samples'] == {k: v[first:end] for k, v in expected.items()}
            if end == window['count']:
                assert 'next' not in chunk and 'remaining' not in chunk
            else:
                assert chunk['next'] == end and chunk['remaining'] == window['count'] - end
            first = end
    adc.write_text(json.dumps(dict(report, slotOffsetBytes=1921)))
    c.call('open', **page, error=True)
    c.close()


def large():
    c = Client()
    sizes = {}

    def measure(label, tool, **args):
        start = time.monotonic()
        item = c.call(tool, **args)
        duration = (time.monotonic() - start) * 1000
        sizes[label] = c.last_bytes
        print(f'{label:<24} {duration:9.2f} ms  {c.last_bytes:8} bytes')
        return item

    frame = measure('4 x 2M simulation', 'open', source='demo', count=2_000_000)
    fid = frame['frameId']
    full = measure('4 x 2M measurements', 'measure', frameId=fid)
    selected = measure('4 x 2 fields', 'measure', frameId=fid, fields=['rms', 'frequencyHz'])
    assert sizes['4 x 2 fields'] < sizes['4 x 2M measurements']
    assert full['measurements']['A0']['rms'] == selected['measurements']['A0']['rms']
    assert math.isclose(selected['measurements']['A0']['frequencyHz'], 1000)
    args = dict(frameId=fid, channel='A0', maxFFT=1_048_576, binCount=32, peakCount=3)
    first = measure('1M FFT, 32 bins', 'spectrum', **args)
    next_page = measure('next 32 bins', 'spectrum', **args, firstBin=first['nextBin'])
    assert first['peaks'] == next_page['peaks'] and first['fftSize'] == 1_048_576
    band = measure('band RMS, 990-1010 Hz', 'spectrum', **dict(args, lowHz=990, highHz=1010))
    assert math.isclose(band['band']['rms'], 2 ** -0.5, rel_tol=1e-5)
    envelope = measure('64 bins per channel', 'samples', frameId=fid, bins=64)
    assert len(envelope['envelope']['B0']) == 64
    measure('32 exact samples', 'samples', frameId=fid, mode='raw', count=32, channels=['A0'])
    tone = measure('2M single-tone', 'audio', frameId=fid, channel='A0', maxFFT=262144)
    assert abs(tone['audio']['fundamentalHz'] - 1000) < 1e-6
    lite = measure('cached THD + SNR', 'audio', frameId=fid, channel='A0', maxFFT=262144, fields=['thdDB', 'snrDB'])
    assert 'harmonics' not in lite['audio']
    meter = measure('2M DMM AC', 'dmm', frameId=fid, channel='A0', mode='ac', gateSamples=1000)
    assert meter['dmm']['total'] == 2000 and math.isclose(meter['dmm']['latest']['value'], 2 ** -0.5)
    measure('cached DMM gates', 'dmm', frameId=fid, channel='A0', mode='ac', gateSamples=1000,
            offset=12, limit=4, fields=['value'])
    counter = measure('2M reciprocal counter', 'counter', frameId=fid, channel='A0', gateSamples=10000)
    assert counter['counter']['total'] == 199 and math.isclose(counter['counter']['statistics']['mean'], 1000)
    measure('cached counter gates', 'counter', frameId=fid, channel='A0', gateSamples=10000,
            limit=4, offset=17, fields=['edges'])
    p = c.call('open', source='demo', shape='pwm', count=2_000_000)['frameId']
    status = measure('2M PWM duty', 'pwm', frameId=p, channel='A0', fields=['dutyPercent'])
    assert status['pwm']['total'] == 19998
    measure('cached PWM cycles', 'pwm', frameId=p, channel='A0', fields=['dutyPercent'], offset=10, limit=4)
    n = c.call('open', source='demo', shape='nrz', count=2_000_000)['frameId']
    status = measure('2M NRZ eye', 'integrity', frameId=n, channel='A0')
    assert status['integrity']['eye']['maskHits'] == 0
    measure('cached SI rise', 'integrity', frameId=n, channel='A0', fields=['rising'])
    worst = measure('2M worst TIE', 'integrity', frameId=n, channel='A0', fields=['timing'])
    assert worst['integrity']['timing']['worst']['count'] == 2
    measure('cached TIE page', 'integrity', frameId=n, channel='A0', fields=['timing'], offset=28, limit=4)
    tdm = measure('TDM demo', 'open', source='demo', protocol='tdm')
    measure('identify TDM', 'detect', frameId=tdm['frameId'])
    measure('cached TDM scan', 'detect', frameId=tdm['frameId'])
    pcm = measure('4 x 1024 PCM', 'pcm', **tdm['decode'])
    assert pcm['count'] == 1024
    probe = measure('PCM3 audio levels', 'audio', frameId=pcm['frameId'], channel='PCM3',
                    fields=['dBFS', 'fundamentalHz', 'thdnPercent'])
    assert abs(probe['audio']['fundamentalHz'] - 3000) < .01
    c.close()


def large_serial_audio():
    # Both the input page and its measurement window begin mid-frame. The
    # last sample must still link back to the correct word deep in the trace.
    n, origin, skip = 2_000_000, 19, 34
    words = 0
    c = Client()
    try:
        for bus in ['i2s', 'lj', 'rj', 'tdm']:
            tone = {'tone': True} if bus == 'i2s' else {}
            source = c.call('open', source='demo', first=origin, count=n, protocol=bus, **tone)
            setup = dict(source['decode'], first=skip, count=n - skip)
            slots, span = (4, 256) if bus == 'tdm' else (2, 192)
            bit_start = 34 if bus == 'rj' else 2
            pcm = c.call('pcm', **setup, slotIndices=list(reversed(range(slots))))
            assert pcm['count'] == (n + origin) // span - 1
            assert pcm['metadata']['details']['sourceFirst'] == str(span + bit_start)
            assert pcm['parentFirst'] == skip and pcm['parentCount'] == n - skip
            assert abs(1 / pcm['intervalS'] - 48000) < 1e-6
            link = pcm['eventMap']
            assert link['stride'] == slots
            for first in range(0, pcm['count'], 1024):
                count = min(pcm['count'] - first, 1024)
                chunk = c.call('samples', frameId=pcm['frameId'], mode='raw', first=first, count=count)
                for slot in range(slots):
                    amplitude = 24000 - 4000 * slot
                    expected = [round(amplitude * math.sin(math.tau * (i + 1) * (slot + 1) / 64)) / 32768
                                for i in range(first, first + count)]
                    assert chunk['samples'][f'PCM{slot}'] == expected, (bus, slot, first)
                    words += count
            for slot in range(slots):
                channel = f'PCM{slot}'
                report = c.call('audio', frameId=pcm['frameId'], channel=channel,
                                fields=['fundamentalHz', 'dBFS'])['audio']
                assert abs(report['fundamentalHz'] - 750 * (slot + 1)) < .01
                assert abs(report['dBFS'] - 20 * math.log10((24000 - 4000 * slot) / 32768)) < .01
                pos = pcm['count'] - 1
                offset = link['offsets'][channel] + pos * slots
                event = c.call('decode', **setup, offset=offset, limit=1)['events'][0]
                assert int(event['fields']['sample']) == chunk['samples'][channel][-1] * 32768
                assert event['first'] + origin == bit_start + (pos + 1) * span + slot * (span // slots)
            for frame in [source, pcm]:
                c.call('close', frameId=frame['frameId'])
        print(f'Four 2M-sample captures matched {words} PCM values, 10 tones and final source word positions')
    finally:
        c.close()


if __name__ == '__main__':
    demo()
    signal_sources()
    meters()
    audio_analysis()
    signal_analysis()
    logic()
    averaging()
    reference()
    with tempfile.TemporaryDirectory() as folder:
        files(Path(folder))
    if '--large' in sys.argv:
        large()
        large_serial_audio()
    print('MCP integration passed: exact samples, spectra, peak windows, averaging, cache eviction, isolated files, snapshots')
