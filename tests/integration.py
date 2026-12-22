"""End-to-end tests against a host without the configuration client."""
import argparse
import json
import math
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
import pxie
from tools.inspect_niscope import inspect_packages, report, FILE_SHA256
from tools.prepare_topaz import verified

OUT = ROOT / 'build/tests'


def cli(*args, code=0):
    p = subprocess.run([OUT / 'cli', *args], capture_output=True, text=True, timeout=30)
    if p.returncode != code:
        raise AssertionError(f'{args} expected exit {code}, got {p.returncode}: {p.stderr[:300]}')
    return p.stdout


def archives(folder):
    subprocess.run([OUT / 'check-archive', folder], check=True, timeout=30)
    subprocess.run([OUT / 'check-playback', folder], check=True, timeout=30)
    for v in (80,82):
        d=ROOT/'docs'/f'v{v}-shared'
        target=folder/f'pair-{v}.csv'
        document=d/f'v{v}-session.json'
        cli('pair-export',document,target)
        assert target.read_bytes()==(d/'paired.csv').read_bytes()
        cli('pair-export',document,target,code=1)
        assert target.read_bytes()==(d/'paired.csv').read_bytes()
    for document in ['v77-finite/v77-session.json','v81-stream/v81-session.json']:
        target=folder/'unpaired.csv'
        cli('pair-export',ROOT/'docs'/document,target,code=1)
        assert not target.exists()
    report=ROOT/'docs/v45-session.json'
    info=json.loads(cli('window-info',report,'B1'))
    assert info['transferBytes']==16640 and info['firstSlotWord']==255*4 and info['divisor']==1
    assert info['wordCount']==8192 and info['referenceIndexEstimate']==1024 and info['internalPattern']
    assert not any(info[k] for k in ('timebaseVerified','calibrated','channelMappingVerified','synchronizationVerified'))
    assert all(x['low']==-171 and x['high']==511 for x in info['columns'])
    target=folder/'dma-window.csv'
    assert json.loads(cli('window-export',report,target,'B1'))==info
    rows=target.read_text().splitlines()
    assert len(rows)==8193 and rows[1].startswith('B,1,1020,') and rows[-1].startswith('B,1,9211,')
    cli('window-export',report,target,'A2',code=1)
    cli('window-info',ROOT/'docs/v45-A-wave.raw','A2',code=1)
    cli('window-info',report,'C1',code=1)
    cli('window-info',folder/'v37-A-wave.raw',code=1)
    assert target.read_text().splitlines()==rows
    path = folder / 'finite.pxcap'
    info = json.loads(cli('archive-info', path, '3'))
    assert info['header']['origin'] == 'fixture' and info['records']==3
    assert info['selectedTrigger']==dict(record=3,ticks=dict(A=40000,B=40004),correctedSkewTicks=1)
    calibrated = folder / 'capture.csv'
    cli('archive-export',path,calibrated,'2','63','5')
    rows = calibrated.read_text().splitlines()
    assert len(rows)==6 and rows[0]=='time_s,A0,A1,B0,B1'
    assert abs(float(rows[1].split(',')[0])+4e-10)<1e-20
    assert float(rows[1].split(',')[1])==-961*0.0005
    cli('archive-raw',path,calibrated,code=1)
    assert calibrated.read_text().splitlines()==rows
    stream = folder / 'stream.pxcap'
    raw = folder / 'codes.csv'
    cli('archive-export',stream,raw,code=1)
    assert not raw.exists()
    cli('archive-raw',stream,raw,'1','2046','20')
    assert raw.read_text().splitlines()[-1]=='2054,6,4102,8198,12294'
    for args in (('0',),('4',),('1','-1'),('1','nan'),('1','0','2000001')):
        cli('archive-raw',path,folder/'invalid.csv',*args,code=1)
    assert not (folder/'invalid.csv').exists()
    broken=folder/'broken.pxcap'
    broken.write_bytes(path.read_bytes()[:-1])
    cli('archive-info',broken,code=1)
    cli('archive-export',broken,folder/'invalid.csv','1','0','1',code=1)
    assert not (folder/'invalid.csv').exists()
    print('Archive CLI: checked segment selection, time origin, tail, invalid inputs and no overwrite')


def files(folder):
    archives(folder)
    help_text = cli('help')
    assert 'configure-' not in help_text and 'fpga-query' not in help_text
    settings = json.loads(cli('example'))
    settings.update(samples=1000, pretrigger=250, records=3)
    config, wave, out = [folder / v for v in ('settings.json', 'wave.csv', 'window.csv')]
    config.write_text(json.dumps(settings))
    plan = json.loads(cli('plan', config))
    assert plan['appliedToHardware'] is False and plan['payloadBytes'] == 24000
    names = ['A0', 'A1', 'B0', 'B1']
    with wave.open('x') as stream:
        print('time_s', *names, sep=',', file=stream)
        for i in range(5000):
            samples = [math.sin(2 * math.pi * i * j / 250 + 0.25) for j in range(1, 5)]
            print(i / 125e6, *samples, sep=',', file=stream)
    info = json.loads(cli('analyze', wave, config))
    assert info['source'] == 'file' and len(info['records']) == 3
    for record in info['records']:
        assert record['triggerSample'] - record['firstSample'] == 250
        assert record['samples'] == 1000
        for j, name in enumerate(names, start=1):
            reading = record['measurements'][name]
            assert abs(reading['frequencyHz'] - j * 5e5) < 10
            assert abs(reading['rmsV'] - 2 ** -0.5) < 1e-8
    cli('export', wave, out, config, '2')
    first = out.read_bytes()
    cli('export', wave, out, config, '1', code=1)
    assert out.read_bytes() == first
    clip = json.loads(cli('analyze', out))
    assert abs(clip['fileStartS'] + 2e-6) < 1e-14
    assert clip['records'][0]['samples'] == 1000
    cli('export', wave, folder / 'missing.csv', config, '4', code=1)
    assert not (folder / 'missing.csv').exists()
    finite = json.loads(cli('example', 'finite'))
    config.write_text(json.dumps(finite))
    plan = json.loads(cli('plan', config))
    assert plan['dma']['aggregateSourceBytesPerSecond'] == 20e9 and plan['payloadBytes'] == 64e6
    assert plan['dma']['strategy'] == 'captureThenFetch' and plan['synchronization']['armOrder'] == ['B', 'A']
    assert not plan['synchronization']['routeVerified']
    stream = json.loads(cli('example', 'continuous'))
    stream['samples'] = 1024
    config.write_text(json.dumps(stream))
    plan = json.loads(cli('plan', config))
    assert plan['streaming']['ringBytes'] == 65_536 and not plan['streaming']['throughputVerified']
    assert plan['dma']['aggregateSourceBytesPerSecond'] == 40e6
    assert plan['streaming']['rawBytesPerSecond'] == 80e6 and plan['streaming']['rawRateFits']
    assert plan['streaming']['rawRingBytes'] == 131072
    blocks = json.loads(cli('analyze', wave, config))['records']
    assert [b['samples'] for b in blocks] == [1024] * 4 + [904]
    assert all('triggerSample' not in b for b in blocks)
    tail = folder / 'last.csv'
    cli('export', wave, tail, config, '5')
    assert abs(float(tail.read_text().splitlines()[1].split(',')[0]) - 4096 / 125e6) < 1e-14
    stream['minimumRateHz'] = 1.25e9
    config.write_text(json.dumps(stream))
    cli('plan', config, code=1)
    cli('example', 'invalid', code=1)
    print('Two modes: segmented capture, continuous budget and gapless replay with partial tail passed')
    print('File workflow: four traces, three records, timing, frequency, RMS and protected export passed')


def ni(folder):
    parts = inspect_packages(ROOT / 'build/ni-linux')
    evidence = report(parts)
    path = folder / 'test.cfg'
    image = parts['cfg']
    path.write_bytes(image)
    fw = json.loads(cli('firmware', path))
    assert fw['sha256'] == FILE_SHA256 and fw['payloadSHA256'] == evidence['payloadSHA256']
    assert fw['payloadWords'] == evidence['words'] and not fw['loadedToDevice']
    assert verified(image) == image
    subprocess.run([OUT / 'topaz', path], check=True, timeout=30)
    for bad in (parts['other'], image[:-1], image + b'\0',
                bytes([image[0] ^ 1]) + image[1:], image[:-1] + bytes([image[-1] ^ 1])):
        path.write_bytes(bad)
        cli('firmware', path, code=1)
        try:
            verified(bad)
        except ValueError:
            pass
        else:
            raise AssertionError('corrupted or unrelated image was accepted')
    print('NI package, firmware identity and five rejection cases passed')


def live():
    a = pxie.check(pxie.scan())
    b = json.loads(cli('status', '--require-capabilities'))
    assert a['capabilities_ok'] and a['routing_ok'] and b['capabilitiesOK']
    assert a['fpga_signatures_ok'] == b['fpgaSignaturesOK']
    assert a['inventory_ok'] == b['inventoryOK']
    assert a['inventory_by_card'] == b['inventoryByCard']
    assert a['startup_by_card'] == b['startupByCard']
    assert a['adc_alignment_ok'] == b['adcAlignmentOK']
    assert not a['acquisition_supported'] and not b['acquisitionSupported']
    for name, py, native in zip('AB', a['cards'], b['cards']):
        assert int(py['registry_id'], 16) == native['registryID']
        assert py['bdf'] == native['bdf'] and py['port'] == native['port']
        actual = dict(native['probe'])
        if actual.get('ProbeVersion') == 25 and actual.get('RecordFailure') == 7:
            # v25 published a full UInt64 missing sentinel in the registry.
            # Int on Apple Silicon encodes this same bit pattern as -1.
            for key in ('RecordAfterCount', 'RecordAfterBytes'):
                assert actual[key] == -1 and py['probe'][key] == 2**64 - 1
                actual[key] += 2**64
        assert py['probe'] == actual, 'snapshot changed or parsers diverged'
        assert py['verified_at_load'] == b['fpgaByCard'][name]['verifiedAtLoad']
        assert py['fpga_signature_ok'] == b['fpgaByCard'][name]['lastSignatureOK']
        print(name, native['bdf'], 'port', native['port'], b['fpgaByCard'][name])
    report = json.loads(cli('preflight'))
    assert report['plan']['appliedToHardware'] is False
    if b['inventoryOK']:
        assert json.loads(cli('status', '--require-inventory'))['inventoryOK']
        for name, info in b['inventoryByCard'].items():
            assert report['boards'][name]['declaredOnboardBytes'] == info['declaredBytes']
            latest = b['startupByCard'].get(name, info)
            assert report['boards'][name]['adcClockFlag'] == bool(latest['adcStatus'] & 0x10000)
            assert report['boards'][name]['withinDeclaredCapacity'] is True
    print('Live inventory: Python and Swift agree on both DriverKit snapshots')


if __name__ == '__main__':
    if not __debug__:
        raise RuntimeError('Do not disable assertions')
    parser = argparse.ArgumentParser()
    parser.add_argument('--ni', action='store_true')
    parser.add_argument('--live', action='store_true')
    options = parser.parse_args()
    with TemporaryDirectory(dir=OUT) as temp:
        files(Path(temp))
        if options.ni:
            ni(Path(temp))
    if options.live:
        live()
