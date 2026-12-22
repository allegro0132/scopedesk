"""Extract a validated waveform from the original single-shot report, offline.

No subprocess, IOKit or device access. The output is derived from rawWords16.
It is not a second cache read and cannot substitute for the signed report.
"""
import argparse
import hashlib
import json
from pathlib import Path
import sys

if __package__:
    from .verify_session import adc_normal, check, check_timed, check_wave, require, waited, wave_seek, wave_size
else:
    from verify_session import adc_normal, check, check_timed, check_wave, require, waited, wave_seek, wave_size


def extract(root, version, name, record=1):
    require(record==1 or (version>=32 and record==2),'unsupported record')
    step='wave2' if record==2 else 'wave'
    group='SecondWave' if record==2 else 'Wave'
    require(name in ('A', 'B') and version >= 28, 'unsupported version or board')
    prefix = f'v{version}-'

    def read(key):
        return json.loads((root / (prefix + key + '.json')).read_bytes())

    phase = step + '-' + name.lower()
    a = read(phase)['cards']
    b = read('host-' + phase)['cards']
    base = 'events-b' if version==29 else 'record-b'
    if record==2:
        base='wave-'+name.lower()
    elif name=='B':
        base='wave2-a' if version>=32 else 'wave-a'
    previous=read(base)['cards']
    require(len(a) == len(b) == len(previous) == 2, 'missing card')
    for i, label in enumerate('AB'):
        p = a[i]['probe']
        check(a[i], label, port=2+i, via_8379=True, pci='1093:c4c4', subsystem='1093:76d0')
        check(b[i], label, registryID=int(a[i]['registry_id'], 16), port=2+i, probe=p)
        check(p, label, PCICommand=0, ProbeVersion=version, RecordReady=1, RecordRestored=1)
        old = previous[i]['probe']
        require(a[i]['registry_id'] == previous[i]['registry_id'], label + ' changed registry id')
        if label == name:
            require(old == {k:v for k,v in p.items() if not k.startswith(group)}, 'unrelated change')
        else:
            require(old == p, 'peer changed')

    card = a['AB'.index(name)]
    event = read(name + '-' + step)
    segment=None
    if waited(version) or version>=56:
        timed=read(name+'-timed')
        check_timed(timed,phase,name,card['registry_id'],version=version)
        segment=timed['events']['segments'][record-1]
    data = check_wave(event, phase, name, card['registry_id'],seek_pair=version>=57,size=wave_size(version),seek=wave_seek(version,segment),
                      record=record if version>=32 else None,stride=262144 if version>=33 else 16384,normal=adc_normal(version))
    d = event['dma']
    status={'Wave'+k[len(group):]:v for k,v in card['probe'].items() if k.startswith(group)}
    check(status, phase, WaveFailure=0, WaveReady=1, WaveRestored=1, WaveDMA=0xeff,
          WaveFlags=event['flags'], WavePrepared=3, WaveCompleted=3, WaveStopped=65535,
          WaveReads=d['registerReads'], WaveWrites=d['registerWrites'], WaveRoute=1,
          WaveEvidence=d['evidence'], WaveBytes=len(data), WaveChanged=len(data)//8)
    dest = root / (prefix + name + '-' + step + '.raw')
    with dest.open('xb') as file:
        file.write(data)
    require(data == dest.read_bytes(), 'saved payload mismatch')
    return {'card': name, 'record':record, 'bytes':len(data), 'sha256':hashlib.sha256(data).hexdigest(),
            'encoding':'leftAligned10' if adc_normal(version) else event['testEncoding'], 'source':'singleShotReport'}


if __name__ == '__main__':
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('--version', type=int, required=True)
    cli.add_argument('card', choices=['A', 'B'])
    cli.add_argument('--root', type=Path, default=Path('build'))
    cli.add_argument('--record', type=int, choices=(1,2), default=1)
    args = cli.parse_args()
    try:
        print(json.dumps(extract(args.root, args.version, args.card, args.record)))
    except (OSError, ValueError, KeyError, IndexError, TypeError) as exc:
        sys.exit(f'Waveform export stopped: {exc}')
