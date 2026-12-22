"""Replay the v223 START stop and v224 input-edge waits from local archives."""
import json
from pathlib import Path
from shutil import copytree
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools import check_threshold as preview
from tools.verify_launch import same
from tools.verify_session import verify, require


def refusal(root):
    evidence = verify(root, 223)
    require(evidence['stoppedAt'] == 'comparator-start-a' and not evidence['completed']
            and not evidence['comparatorVerified'] and not evidence['armed']
            and not evidence['peerAttempted'] and not evidence['cursorMeasured']
            and not evidence['waveformBytes'] and not evidence['startPulses'],
            'stopped analog start accepted as a capture')
    count = 0
    with TemporaryDirectory() as temp:
        working = Path(temp) / 'copy'
        copytree(root, working, symlinks=True)
        require(same(verify(working, 223), evidence), 'copy did not replay')

        def invalid():
            nonlocal count
            try:
                verify(working, 223)
            except ValueError:
                count += 1
            else:
                raise AssertionError('altered stop evidence accepted')

        # Alter both views together so equality of host and PCI inventory
        # cannot hide the mutation from the historical state check.
        paths = [working / ('v223-' + prefix + 'comparator-start-a.json')
                 for prefix in ('', 'host-')]
        for name in list(evidence['comparatorStop']) + ['PCICommand', 'Recheck']:
            for index in (0, 1):
                for path in paths:
                    data = preview.read(root / path.name)
                    probe = data['cards'][index]['probe']
                    probe[name] = probe.get(name, 0) ^ 1
                    path.write_text(json.dumps(data))
                invalid()
        for path in paths:
            path.write_bytes((root / path.name).read_bytes())
        marker = working / 'v223-A-comparator-start.json'
        marker.write_bytes(b'{}')
        invalid()
        marker.write_bytes(b'')
        for suffix in ('A-comparator-start-cache', 'B-comparator-start', 'both', 'preflight', 'live'):
            extra = working / ('v223-' + suffix + '.json')
            extra.write_bytes(b'{}')
            invalid()
            extra.unlink()
        require(same(verify(working, 223), evidence), 'restored evidence')
    return count


def waits(root):
    session = verify(root, 224)
    levels = {}
    for name, channel, ascending, request, width, opts in [
            ('A', 0, True, '101.125', 'h5', dict(center=(-2, 1), ac='0', load='1')),
            ('B', 1, False, '-86.25', 'auto', {})]:
        report = session['inputs'][name]['report']
        p = preview.predict(root, 224, name, channel, ascending, request, width, records=True, **opts)
        preview.check(preview.read(root / f'v224-{name}-preview-record.json'), p)
        expected = preview.record_selector(p['step'], ((1000, 20), (1000, 20)),
                                           channel + 2 * int(not ascending), preview.WIDTHS.index(width),
                                           p['pathKey'] >> 16)
        require(expected[0] == report['key'] and p['nominalUV'] == report['levelMV'] * 1000
                and all(p[k] == report[k] for k in ('card', 'registryID', 'tableSHA256', 'input', 'rising',
                                                     'rangeMV', 'lowDAC', 'highDAC')), 'preview and host disagree')
        f = report['fields']
        require(f['InputTarget'] == 16 and f['InputOrigin'] == (1 if name == 'A' else 3)
                and 40000 <= report['waitUS'] < 50000 and not any(f['Input' + k] for k in
                ('Records', 'EventBytes', 'Frames', 'Master', 'Retained', 'Pages', 'Transfers')),
                'invalid no-edge exit')
        levels[name] = dict(requestedUV=p['requestedUV'], selectedUV=p['nominalUV'],
                            predictedMV=p['activeMV'], predictedRearmMV=p['rearmMV'],
                            lowDAC=p['lowDAC'], highDAC=p['highDAC'], waitUS=report['waitUS'])
    return levels


if __name__ == '__main__':
    parent = Path(sys.argv[1]) if len(sys.argv) == 2 else Path('build')
    print(json.dumps(dict(refusalMutations=refusal(parent/'verified-v223'),
                          disconnectedWaits=waits(parent/'verified-v224'),
                          externalVoltageVerified=False), indent=2, allow_nan=False))
