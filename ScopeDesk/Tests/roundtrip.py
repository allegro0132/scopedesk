"""Check the desktop export path against an independent stdio server process."""
import csv
import json
import math
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from mcp_session import BUILD, Client
import rf_examples


def verify(client, root):
    def capture(name):
        return client.call('open', source='file', file=name)

    def suggested(page, tool, **overrides):
        hint = page['analysis']
        assert hint['name'] == 'scope_' + tool
        args = hint['arguments']
        assert args['frameId'] == page['frameId']
        return client.call(tool, **dict(args, **overrides))

    report = json.loads((root / 'report.json').read_text())
    page = capture('capture.scope')
    fid = page['frameId']
    assert page['sourceFirst'] == report['sourceFirst'] == 900 and page['count'] == report['count'] == 2048
    assert page['startS'] == report['startS']
    details = page['metadata']['details']
    assert details['triggerSample'] == '1000' and details['cursorASample'] == '900'
    assert details['cursorBSample'] == '2947' and details['gate'] == 'cursors'
    metrics = client.call('measure', frameId=fid)['measurements']
    for channel in page['channels']:
        assert metrics[channel] == report['measurements'][channel]
    search = client.call('events', frameId=fid, channel='A0', level=0, hysteresis=.01, length=16)
    assert search['matches'][0]['index'] + page['sourceFirst'] == report['trigger']['sample']
    comparison = client.call('compare', frameId=fid, channel='A0', other='A1', maxLag=250)['comparison']
    assert all(v == report['comparison'][k] for k, v in comparison.items())
    fft = client.call('spectrum', frameId=fid, channel='A0', lowHz=0, highHz=2500, binCount=2048)
    assert fft['band'] == report['spectrum']['band'] and fft['peaks'] == report['spectrum']['peaks']
    assert suggested(page, 'spectrum', binCount=2048) == fft
    with (root / 'spectrum.csv').open() as f:
        rows = list(csv.reader(f))[1:]
        assert len(rows) == len(fft['amplitudes'])
        assert all(float(row[0]) == i * fft['binHz'] and float(row[1]) == fft['amplitudes'][i]
                   for i, row in enumerate(rows))
    derived = client.call('math', frameId=fid, op='subtract', channel='A0', other='A1')
    saved = capture('math.scope')
    assert 'analysis' not in saved  # the spectrum used A0, which is absent from this M-only export
    delta = client.call('compare', frameId=derived['frameId'], channel='M', other='M', otherFrameId=saved['frameId'])
    assert delta['comparison']['rmsDifference'] == 0
    assert client.call('measure', frameId=saved['frameId'])['measurements']['M'] == report['measurements']['M']
    for filename in ['capture.csv', 'trigger.csv']:
        item = capture(filename)
        assert item['count'] == 2048
        if filename == 'trigger.csv':
            assert math.isclose(item['startS'] + 100 * item['intervalS'], 0, abs_tol=1e-18)
        else:
            assert math.isclose(item['startS'], report['startS'])
        for channel in item['channels']:
            result = client.call('compare', frameId=fid, channel=channel, other=channel, otherFrameId=item['frameId'])
            assert result['comparison']['rmsDifference'] == 0

    def exported(name):
        page = capture(name + '.scope')
        report = json.loads((root / (name + '.json')).read_text())
        assert all(page[key] == report[key] for key in ('sourceFirst', 'count', 'startS', 'intervalS'))
        with (root / (name + '.csv')).open() as file:
            rows = list(csv.DictReader(file))
        return page, report, rows

    # An exported selection keeps absolute source positions, but local sample
    # indices in the newly opened snapshot start at zero.
    def check_region(row, event, page, report):
        assert int(row['first']) == event['first'] + report['first']
        assert int(row['sourceFirst']) == event['first'] + page['sourceFirst']
        assert int(row['count']) == event['count']
        assert math.isclose(float(row['time_s']), page['startS'] + event['first'] * page['intervalS'])
        assert math.isclose(float(row['duration_s']), event['count'] * page['intervalS'])

    for name in ('pwm', 'integrity'):
        page, report, rows = exported(name)
        assert report['sourceFirst'] > report['first'] > 0 and report['gate'] == 'cursors'
        expected = report[name]
        params = dict(frameId=page['frameId'], channel=report['primary'], **expected['settings'])
        actual = client.call(name, **params, limit=96)[name]
        assert suggested(page, name, limit=96)[name] == actual
        assert actual['levels'] == expected['levels']
        if name == 'pwm':
            assert 0 < len(rows) == actual['matches'] == expected['issueCount'] < expected['total']
            for field in ('dutyPercent', 'periodS', 'frequencyHz', 'highSamples', 'lowSamples'):
                assert actual[field] == expected[field]
            for row, cycle in zip(rows, actual['cycles']):
                check_region(row, cycle, page, report)
                assert int(row['index']) == cycle['index']
                assert row['issues'].split('|') == cycle['issues']
                assert float(row['dutyPercent']) == cycle['dutyPercent']
                assert float(row['crossingSample']) == report['first'] + cycle['crossingSample']
                assert math.isclose(float(row['crossing_s']), page['startS'] + cycle['crossingSample'] * page['intervalS'])
                assert float(row['frequency_Hz']) == cycle['frequencyHz']
            assert len(actual['cycles']) == len(rows)
        else:
            eye, reference = actual['eye'], expected['eye']
            assert eye['maskHits'] == reference['maskHits'] == sum(int(r['count']) for r in rows)
            assert len(rows) == eye['maskEvents'] == reference['maskEvents'] > 0
            for field in ('eyeHeight', 'eyeWidthUI', 'jitterRmsUI', 'jitterPeakToPeakS', 'uiSamples'):
                assert math.isclose(eye[field], reference[field], rel_tol=1e-9)
            for direction in ('rising', 'falling'):
                assert math.isclose(actual[direction]['durationS']['mean'], expected[direction]['durationS']['mean'])
            assert math.isclose(eye['crossingSample'] + report['first'], reference['crossingSample'])
            for start in range(0, len(rows), 96):
                if start:
                    eye = client.call(name, **params, limit=96, offset=start)[name]['eye']
                assert len(eye['violations']) == min(len(rows) - start, 96)
                for row, hit in zip(rows[start:], eye['violations']):
                    check_region(row, hit, page, report)
                    assert float(row['minimum']) == hit['minimum'] and float(row['maximum']) == hit['maximum']
            with (root / 'timing.csv').open() as file:
                edges = list(csv.DictReader(file))
            assert len(edges) == actual['crossings'] == expected['timing']['total'] > 0
            timing_page = capture('timing.scope')
            assert timing_page['analysis']['arguments']['eventType'] == 'tie'
            for start in range(0, len(edges), 32):
                timing = client.call(name, **params, fields=['timing'], offset=start, limit=32)['integrity']['timing']
                assert suggested(timing_page, name, offset=start, limit=32)['integrity']['timing'] == timing
                assert timing['worst']['index'] == expected['timing']['worst']['index']
                assert len(timing['events']) == min(len(edges) - start, 32)
                for row, event in zip(edges[start:], timing['events']):
                    check_region(row, event, page, report)
                    assert int(row['index']) == event['index'] and row['rising'] == str(event['rising']).lower()
                    for kind in ('crossing', 'reference'):
                        pos = event[kind + 'Sample']
                        assert math.isclose(float(row[kind + 'Sample']), pos + report['first'])
                        assert math.isclose(float(row[kind + '_s']), page['startS'] + pos * page['intervalS'])
                    assert math.isclose(float(row['tieUI']), event['tieUI'], abs_tol=1e-12)
                    assert math.isclose(float(row['tie_s']), event['tieS'], abs_tol=1e-16)

    for name in ('dmm', 'counter'):
        page, report, rows = exported(name)
        expected = report[name]
        assert len(rows) == expected['total'] > 96
        for start in range(0, len(rows), 67):
            actual = suggested(page, name, offset=start, limit=67)[name]
            assert actual['settings'] == expected['settings']
            assert actual['statistics'] == expected['statistics'] and actual['unit'] == expected['unit']
            assert len(actual['readings']) == min(len(rows) - start, 67)
            for item, row in zip(actual['readings'], rows[start:]):
                assert int(row['index']) == item['index'] and int(row['count']) == item['count']
                assert int(row['first']) == item['first'] + report['first']
                assert int(row['sourceFirst']) == item['first'] + page['sourceFirst']
                assert row['unit'] == actual['unit'] and row['status'] == item['status']
                assert float(row['value']) == item['value']
                length = item['count'] - (1 if name == 'counter' else 0)
                assert math.isclose(float(row['duration_s']), length * page['intervalS'])
                assert math.isclose(float(row['time_s']), page['startS'] + item['first'] * page['intervalS'])
                if name == 'dmm':
                    assert float(row['absolute']) == item['absolute'] and float(row['acRMS']) == item['acRMS']
                else:
                    assert int(row['edges']) == item['edges'] and float(row['frequency_Hz']) == item['frequencyHz']
                    assert math.isclose(float(row['firstEdge']), item['firstEdge'] + report['first'])
    def check_audio(name):
        page, report, rows = exported(name)
        expected = report['audio']
        assert suggested(page, 'audio')['audio'] == expected
        assert 'spectrum' not in expected and len(rows) == len(expected['harmonics']) + 1
        assert float(rows[0]['frequency_Hz']) == expected['fundamentalHz']
        assert float(rows[0]['rms']) == expected['fundamentalRMS'] and float(rows[0]['dBc']) == 0
        for row, h in zip(rows[1:], expected['harmonics']):
            assert int(row['order']) == h['order'] and row['unit'] == expected['unit']
            assert float(row['frequency_Hz']) == h['frequencyHz'] and float(row['rms']) == h['rms']
            assert (float(row['dBc']) if row['dBc'] else None) == h.get('dBc')
        return page, report

    page, report = check_audio('audio')
    assert report['sourceFirst'] > report['first'] > 0 and report['gate'] == 'cursors'
    fft = client.call('spectrum', frameId=page['frameId'], channel=report['primary'],
                      maxFFT=report['audio']['settings']['maxFFT'], window='blackman', binCount=4096)
    with (root / 'audio-fft.csv').open() as file:
        rows = list(csv.reader(file))[1:]
        assert len(rows) == len(fft['amplitudes'])
        assert all(float(row[0]) == i * fft['binHz'] and float(row[1]) == fft['amplitudes'][i]
                   for i, row in enumerate(rows))

    page, report, rows = exported('rf')
    traces = ['meanPower', 'maxPower', 'minPower', 'psd']
    spectrum = suggested(page, 'rf', traces=traces, binCount=1024, rowCount=5)
    assert spectrum['rf'] == report['rf'] and len(rows) == spectrum['totalBins']
    for i, row in enumerate(rows):
        assert int(row['bin']) == i and float(row['frequency_Hz']) == i * spectrum['binHz']
        assert all(float(row[key]) == spectrum['traces'][key][i] for key in traces)
        assert math.isclose(float(row['toneRMS']) ** 2, float(row['meanPower']) * report['rf']['enbwBins'])
    with (root / 'waterfall.csv').open() as file:
        grid = spectrum['waterfall']
        cells = list(csv.DictReader(file))
        assert len(cells) == len(grid['power']) == 5 * 49
        for n, cell in enumerate(cells):
            first, count = grid['sampleRanges'][int(cell['row'])]
            assert int(cell['sourceFirst']) == page['sourceFirst'] + first
            assert int(cell['first']) == report['first'] + first and int(cell['count']) == count
            assert float(cell['maxPower']) == grid['power'][n]
    with (root / 'zero.csv').open() as file:
        series = suggested(page, 'rf', segmentCount=4096)['trend']
        segments = list(csv.DictReader(file))
        assert len(segments) == series['totalSegments'] == len(series['power']) == 31
        for i, row in enumerate(segments):
            first = series['firstSample'] + i * series['hopSamples']
            assert int(row['segment']) == i and int(row['count']) == series['fftSize']
            assert int(row['sourceFirst']) == page['sourceFirst'] + first
            assert int(row['first']) == report['first'] + first and int(row['sourceStride']) == 1
            assert float(row['power']) == series['power'][i]
            assert math.isclose(float(row['rms']) ** 2, series['power'][i])
            t = series['firstTimeS'] + i * series['stepS']
            assert math.isclose(float(row['relative_s']), t)
            assert math.isclose(float(row['time_s']), page['startS'] + t)
    second, held_report, fields = exported('rfhold')
    replay = suggested(page, 'rf', holdFrameIds=[second['frameId']], traces=traces, binCount=1024)
    held = replay['hold']
    assert held['frames'] == 2 and held['segments'] == 62
    assert 'hold' not in suggested(second, 'rf')
    assert held_report['rf'] == suggested(second, 'rf')['rf']
    for key, value in held_report['hold'].items():
        assert held[key] == value, (key, held, value)
    for i, row in enumerate(fields):
        assert int(row['holdFrames']) == 2 and int(row['holdSegments']) == 62
        for column, name in zip(('holdMeanPower', 'holdMaxPower', 'holdMinPower', 'holdPSD'), traces):
            assert float(row[column]) == held['traces'][name][i]

    for kind, records, fields in [
        ('iq', 'points', ['magnitude', 'phaseDeg', 'cyclesPerSample', 'frequencyHz']),
        ('vsa', 'symbols', ['index', 'decision', 'idealI', 'idealQ', 'evmPercent',
                            'magnitudeErrorPercent', 'phaseErrorDeg'])
    ]:
        page, report, rows = exported(kind)
        columns = ['sample', 'sourceSample', 'timeS', 'i', 'q'] + fields
        mapping = dict(timeS='time_s', phaseDeg='phase_deg', frequencyHz='frequency_Hz', evmPercent='evm_percent',
                       magnitudeErrorPercent='magnitudeError_percent', phaseErrorDeg='phaseError_deg')
        for start in range(0, len(rows), 256):
            block = suggested(page, kind, offset=start, limit=256, columns=columns)
            assert block['total'] == len(rows) and block['order'] == columns
            summary = block[kind]
            for name, value in report[kind].items():
                if name in ('firstSample', 'peakSample'):
                    value -= report['first']
                assert summary[name] == value, (kind, name, summary[name], value)
            for row, actual in zip(rows[start:start+256], block[records]):
                for field, value in zip(columns, actual):
                    text = row[mapping.get(field, field)]
                    if value is None:
                        assert text == ''
                    else:
                        if field == 'sample':
                            value += report['first']
                        assert math.isclose(float(text), value, rel_tol=1e-12, abs_tol=1e-15), (kind, field, text, value)
        if kind == 'vsa':
            worst = max(rows, key=lambda item: float(item['evm_percent']))
            assert int(worst['index']) == summary['peakEVM']['index']
            assert block['sourceMap']['sourceStride'] == 4
            assert block['sourceMap']['sourceFirst'] == 4 * page['sourceFirst']
            assert block['centerHz'] == 1e6 and summary['reliable']
            other = capture('vsa.sigmf-meta')
            assert other['sourceFirst'] == page['sourceFirst'] and other['count'] == page['count']
            for ch in ('I', 'Q'):
                result = client.call('compare', frameId=page['frameId'], otherFrameId=other['frameId'], channel=ch, other=ch)
                assert result['comparison']['rmsDifference'] == 0

    protocols = set(next(t for t in client.rpc('tools/list')['tools'] if t['name'] == 'scope_decode')
                    ['inputSchema']['properties']['protocol']['enum'])
    assert protocols == {f.stem[6:] for f in root.glob('logic-*.scope')}
    for protocol in sorted(protocols):
        page, report, rows = exported('logic-' + protocol)
        expected = report['logic']
        replay = suggested(page, 'decode', limit=96)
        assert replay['events'] == expected['events'] and replay['details'] == expected['details'], protocol
        scan = client.call('detect', frameId=page['frameId'])
        assert scan['protocol'] == protocol == expected['options']['bus']
        params = scan['candidates'][0]['decode']
        events = []
        while True:
            block = client.call('decode', **params, offset=len(events), limit=96)
            assert block['total'] == expected['total'] == len(rows)
            assert block['errorCount'] == expected['errorCount'] == 0
            assert all(block.get(key) == expected.get(key) for key in ('baud', 'dataBaud', 'rateHz')), protocol
            if not events:
                assert block['events'] == expected['events'], protocol
            events.extend(block['events'])
            if 'next' not in block:
                break
            assert block['events'] and block['next'] == len(events) <= len(rows)
        assert len(events) == len(rows)
        for i, (row, event) in enumerate(zip(rows, events)):
            check_region(row, event, page, report)
            assert row['protocol'] == protocol and int(row['index']) == i
            assert row['kind'] == event['kind'] and row['errors'] == '|'.join(event['errors'])
            assert json.loads(row['fields_json']) == event['fields']
            assert list(bytes.fromhex(row['bytes_hex'])) == event['bytes']
        if protocol in ('i2s', 'lj', 'rj', 'tdm'):
            derived = client.call('pcm', **page['analysis']['arguments'])
            pcm, audio = check_audio('pcm-' + protocol)
            assert pcm['channels'] == derived['channels'] and pcm['count'] == derived['count'] == 1024
            assert suggested(derived, 'audio')['audio'] == audio['audio']
            wav = capture('pcm-' + protocol + '.wav')
            samples = [client.call('samples', frameId=item['frameId'], mode='raw')['samples']
                       for item in (derived, pcm, wav)]
            assert samples[0] == samples[1] == samples[2]


if __name__ == '__main__':
    # Use opposite languages so that any accidental dependence on translated
    # source labels, field names or display strings is visible in both directions.
    for writer, reader in [('en', 'zh-Hans'), ('zh-Hans', 'en')]:
        with tempfile.TemporaryDirectory() as folder:
            subprocess.run([BUILD / 'test-Desk', '--export-session', folder, writer], check=True)
            client = Client('--root', folder, '--language', reader)
            try:
                verify(client, Path(folder))
                print(f'Cross-language desktop ({writer}) to MCP ({reader}) passed')
            finally:
                client.close()
    rf_examples.generate()
    print('Workbench to MCP passed: trigger, cursors, FFT, math, PWM, eye, meters, audio, WAV, PCM, '
          'RF, waterfall, zero-span, multi-frame hold, IQ, DDC source map, VSA, SigMF and every decoder')
