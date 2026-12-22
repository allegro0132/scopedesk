"""Compare passive-start settings and waveform units in the offline CLI."""
from copy import deepcopy
import json
from pathlib import Path
from subprocess import run, PIPE
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_stream_levels import read_start, read, same, encoded
from verify_stream_wait import seal, HEADER


def verify(host, roots):
    checked = rejected = 0

    def check(command, path, expected):
        nonlocal checked
        result = run([host, command, path], check=True, stdout=PIPE)
        assert same(json.loads(result.stdout), expected), path
        checked += 1

    def deny(command, path, reader):
        nonlocal rejected
        result = run([host, command, path], stdout=PIPE, stderr=PIPE)
        assert result.returncode > 0 and not result.stdout, (path, command)
        try:
            reader(path, fixture=True)
        except (ValueError, KeyError, TypeError, OSError):
            rejected += 1
        else:
            raise AssertionError(f'accepted invalid {command} on {path}')

    for folder in roots:
        for a, b, count in [(0, 0, 0), (1, 1, 0), (3, 3, 0), (3, 14, 3),
                            (2, 13, 3), (4, 4, 3), (5, 5, 3), (0, 11, 1042)]:
            directory = folder / f'level-{a}-{b}-{count}'
            path = directory / ('A.pxstream' if count else 'A-no-start.json')
            start = read_start(path, fixture=True)
            assert start['expired'] == (not count)
            check('stream-start-levels', path, start)
            if count and start['seconds'] == 20:
                levels = read(path, fixture=True)
                assert levels[0]['start'] == start
                check('stream-levels', path, levels)
            else:
                deny('stream-levels', path, read)
        # Every mutation targets a new private copy. Keep a valid frame
        # digest so a changed comparator cannot be rejected by hash alone.
        src = folder / 'level-3-14-3'
        binary = (src / 'A.pxstream').read_bytes()
        n = int.from_bytes(binary[8:16], 'little')
        report = json.loads(binary[48:48+n])
        assert report['origin'] == 'fixture' and report['card'] == 'A'
        original = (src / 'A-front.json').read_bytes()
        plan = json.loads(original)
        with TemporaryDirectory(dir=folder) as tmp:
            path = Path(tmp) / 'A.pxstream'
            side = path.with_name('A-front.json')
            path.write_bytes(binary)

            def reject_both():
                deny('stream-start-levels', path, read_start)
                deny('stream-levels', path, read)

            reject_both()
            for key, field in [('trim', 'meta'), ('front', 'meta'), ('table', 'card'),
                               ('trim', 'registryID'), ('front', 'tableSHA256')]:
                altered = deepcopy(plan)
                if field == 'meta':
                    altered[key][field][2] ^= 1
                else:
                    altered[key][field] = 'B'
                side.write_bytes(encoded(altered).replace(b'/', b'\\/'))
                reject_both()
            alternate = (folder / 'level-3-3-3' / 'A-front.json').read_bytes()
            for payload in (alternate, original + b'\n', encoded(dict(plan, binding=1)).replace(b'/', b'\\/')):
                side.write_bytes(payload)
                reject_both()
            side.unlink()
            side.symlink_to((src / 'A-front.json').resolve())
            reject_both()
            side.unlink()
            side.write_bytes(original)
            for key, word, bits in [('DAC', 12, 1), ('DAC', 12, 1 << 16), ('Tag', 11, 1 << 28),
                                    ('Tag', 11, 1), ('Tag', 11, 2), ('Tag', 11, 1 << 10)]:
                x = deepcopy(report)
                x['front']['fields']['RingFrontEdge' + key] ^= bits
                x['trace'][word] ^= bits
                path.write_bytes(seal(x, binary[HEADER:]))
                reject_both()
            path.write_bytes(binary)
            check('stream-start-levels', path, read_start(path, fixture=True))
            stop = path.with_name('A-no-start.json')
            stop.write_bytes((folder / 'level-3-3-0' / stop.name).read_bytes())
            deny('stream-start-levels', path, read_start)
            deny('stream-start-levels', stop, read_start)
    print(f'Input start CLI: {checked} matching reports, {rejected} invalid or unsupported estimates rejected by both readers')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) < 3:
        sys.exit('usage: verify_start_levels.py HOST WAIT_DIRECTORY ...')
    verify(Path(sys.argv[1]).resolve(), [Path(x) for x in sys.argv[2:]])
