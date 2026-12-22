"""One additional pair of finite records per board on a verified binding.

Default mode replays saved reports without using the installed host or opening
devices. In live mode every action is exclusive, with no resume after a fault.
"""
import argparse
from copy import deepcopy
from hashlib import sha256
import json
from pathlib import Path

if __package__:
    from .prepare_pair import Pair, HOST, ROOT
    from .verify_session import check, check_timed, check_wave, estimate_tick, require, verify, wave_seek
else:
    from prepare_pair import Pair, HOST, ROOT
    from verify_session import check, check_timed, check_wave, estimate_tick, require, verify, wave_seek


def published(prefix, report):
    d = report['dma']
    event = prefix == 'Events'
    fields = dict(Failure=0, Ready=1, Flags=13959 if event else 4095, Restored=1, DMA=0xeff,
                  Stopped=65535, Prepared=3, Completed=3, Reads=d['registerReads'],
                  Writes=d['registerWrites'], Bytes=report['observedBytes'], Evidence=d['evidence'],
                  Changed=report['changedWords' if event else 'changedWords64'], Route=1)
    if event:
        fields.update(Baseline=2, Tags=report['tagMask'])
    return {'Again'+prefix+k: v for k, v in fields.items()}


def controller(report):
    e = report['record']
    fields = dict(Failure=0, Flags=32767, Ready=1, Restored=1, State=e['states'][2], Idle=1,
                  Reads=e['registerReads'], Writes=e['registerWrites'], Polls=e['statePolls'],
                  Stopped=65535, Bytes=e['byteCounts'][0], Count=2, AfterBytes=e['byteCounts'][1],
                  AfterCount=2, InitialCount=e['counterBaseline'][1], InitialBytes=0,
                  Status=int(e['status'], 16), Sources=4, Pulses=e['triggerMask'],
                  IdlePolls=e['idlePolls'], ProgressCount=0)
    result = {'AgainRecord'+k: v for k, v in fields.items()}
    result.update(published('Events', report['events']))
    return result


class Repeat(Pair):
    def transition(self, phase, name, added):
        before = self.last[name]
        require(not before.keys() & added.keys(), phase+' already attempted')
        current = self.snapshot(phase, changed=name, aligned=True)
        check(current, phase, **added)
        require(current == {**before, **added}, phase+' changed previous state')

    def raw(self, key, data):
        file = self.path(key, '.raw')
        if self.live:
            with file.open('xb') as out:
                out.write(data)
        require(file.read_bytes() == data, key+' payload mismatch')

    def run(self, first):
        v = self.version
        require(v in (61,), 'unsupported second pass')
        manifest = first / f'v{v}-session.json'
        initial = verify(first, v)
        require(initial == json.loads(manifest.read_bytes()), 'first session mismatch')
        last = json.loads((first / f'v{v}-live.json').read_bytes())
        ids = [c['registry_id'] for c in last['cards']]
        if self.live:
            require(self.ids == ids and self.root == ROOT / 'build' / f'rearm-v{v}',
                    'wrong endpoints or capture path')
            self.check_signature()
        self.ids = ids
        self.last = {k: card['probe'] for k, card in zip('AB', last['cards'])}
        for name in 'AB':
            a = initial['cards'][name]
            require(a['record']['verified'] and a['recordEvents']['verified'] and
                    all(a[key]['verified'] for key in ('wave', 'secondWave')) and
                    not any(k.startswith('Again') for k in self.last[name]), 'unfinished first pass')
        self.snapshot('baseline', aligned=True)
        require(self.read('baseline')['cards'] == last['cards'], 'different binding')
        output = deepcopy(initial)
        output.update(finitePass=2, firstSessionSHA256=sha256(manifest.read_bytes()).hexdigest(),
                      snapshots=8, synchronized=False)
        for name, rid in zip('AB', ids):
            card = output['cards'][name]
            prior = card['recordEvents']
            previous = int(prior['segments'][-1]['reference'])
            tag = name.lower()
            report = self.host(name, 'timed', f'timed-repeat-{tag}-once', rid)
            check_timed(report, name, name, rid, version=v, previous_reference=previous)
            require(report['events']['hostWindowUS'][0] > prior['hostWindowUS'][1],
                    name+' overlapping host event windows')
            self.transition('record-'+tag, name, controller(report))
            card.update(record=report['record'], recordEvents=report['events'],
                        tickEstimate=estimate_tick(card['stamp'], report['events']))
            if self.live:
                print(name, 'prior', previous, 'new start', report['events']['segments'][0]['start'],
                      'baseline', report['record']['counterBaseline'], flush=True)
        for name, rid in zip('AB', ids):
            card = output['cards'][name]
            for n, label in enumerate(('wave', 'wave2'), 1):
                key = name+'-'+label
                tag = name.lower()
                report = self.host(name, label, f'dma-repeat-{tag}-once', rid, str(n))
                segment = card['recordEvents']['segments'][n-1]
                data = check_wave(report, key, name, rid, size=16640, record=n, stride=262144,
                                  normal=True, seek=wave_seek(v, segment), seek_pair=True)
                self.transition(label+'-'+tag, name, published('Wave' if n==1 else 'SecondWave', report))
                self.raw(key, data)
                report.pop('rawWords16')
                report.update(sha256=sha256(data).hexdigest(), payloadSource='singleShotReport')
                card['wave' if n == 1 else 'secondWave'] = report
                if self.live:
                    print(name, n, report['observedBytes'], report['sha256'][:16], flush=True)
        # Both selector banks must still report the independent event sets.
        # These commands read cached scalars; no further arm or DMA is issued.
        for name in 'AB':
            for n, session in enumerate((initial, output), 1):
                for command, key in (('finite', 'record'), ('record-events', 'recordEvents')):
                    cached = self.host(name, f'{command}-{n}', command, name, str(n))
                    require(cached == session['cards'][name][key], f'{name} pass {n} {command} cache changed')
        self.snapshot('live', aligned=True)
        return output


def replay(first, root, version):
    return Repeat(version, root).run(first)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('version', type=int)
    parser.add_argument('--capture-disconnected', nargs=2, metavar=('A_ID','B_ID'))
    args = parser.parse_args()
    version = args.version
    first = ROOT / 'build' / f'verified-v{version}'
    root = ROOT / 'build' / f'rearm-v{version}'
    if args.capture_disconnected:
        root.mkdir()
    pair = Repeat(version, root, args.capture_disconnected)
    session = pair.run(first)
    if pair.live:
        require(session == replay(first, root, version), 'capture replay mismatch')
        with pair.path('session').open('x') as out:
            json.dump(session, out, indent=2, ensure_ascii=False)
            out.write('\n')
    require(pair.read('session') == session, 'second session mismatch')
    print('Verified two independent arms per card, eight windows, immutable first session.')


if __name__ == '__main__':
    main()
