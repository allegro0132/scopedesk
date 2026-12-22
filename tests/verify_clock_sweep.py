"""Exercise the v198 rate handoffs on early-stop and complete synthetic recordings."""
from copy import deepcopy
from hashlib import sha256
import json
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_stream_codes import measurement, same
from tools.verify_ring import HEADER, check_stream_order, inspect


def run(root, host=None, complete=False):
    rejected = 0

    def invalid(call, *args):
        nonlocal rejected
        try:
            call(*args)
        except ValueError:
            rejected += 1
        else:
            raise AssertionError('corrupt sweep accepted')

    old, frames = {}, 0
    with tempfile.TemporaryDirectory(dir=root) as tmp:
        damaged = Path(tmp) / 'A.pxstream'
        for i in range(12):
            file = root / f'sweep-{i+1}' / 'A.pxstream'
            seconds, divider, limit = [(6, 2500, 782), (9, 5000, 586), (15, 12500, 391)][i//4]
            measured, data, state, summary = measurement(file, True)
            n = limit if complete else 2
            frames += n
            assert summary['stoppedEarly'] is not complete
            assert measured['origin'] == 'fixture' and not measured['voltageVerified']
            assert data['seconds'] == seconds and state['StreamDivisor'] == divider
            assert state['RingRound'] == state['RingClosed'] == i+1 and state['RingLimit'] == limit
            assert state['RingPrevious'] == old.get('StreamStable', 0)
            assert state['RingFrontKey'] == 10000 + ((0, 141, 171, 0)[i%4] << 16)
            assert state['StreamClockSteps'] == 31 and state['StreamClockRatio'] == 0x02000000 | divider
            assert (summary['frames'], summary['matches'], summary['groups']) == (n, n-1, n*3840)
            check_stream_order(old, None, seconds)
            check_stream_order(old, state, seconds)
            invalid(inspect, file)
            for other in (5, 6, 9, 15, 1, 4, 8, 16, 40, 45, 180, 900):
                if other != seconds:
                    invalid(check_stream_order, old, state, other)
            if i:
                for key in ('RingRound', 'RingClosed', 'StreamClockSteps', 'StreamClockRatio', 'RingLimit',
                            'RingFrontKey', 'RingSource', 'StreamDivisor'):
                    altered = dict(old)
                    altered[key] ^= 1
                    invalid(check_stream_order, altered, state, seconds)
            for key in ('RingRound', 'RingClosed', 'RingLimit', 'StreamDivisor', 'RingFrontKey',
                        'RingSource', 'StreamClockSteps', 'StreamClockRatio'):
                altered = dict(state)
                altered[key] ^= 1
                invalid(check_stream_order, old, altered, seconds)

            if host:
                output = subprocess.run([host, 'stream-codes', file], check=True, stdout=subprocess.PIPE).stdout
                assert same(json.loads(output), measured)
                levels = subprocess.run([host, 'stream-levels', file], capture_output=True)
                assert levels.returncode and not levels.stdout
            if complete:
                # The early-stop suite below flips individual receipt bits.
                # Avoid writing multi-gigabyte duplicates of full files.
                old = state
                continue
            body = file.read_bytes()[HEADER:]
            def reseal(candidate):
                payload = json.dumps(candidate, sort_keys=True, separators=(',', ':')).encode()
                h = b'SD200R01' + len(payload).to_bytes(8, 'little') + sha256(payload).digest() + payload
                assert len(h) < HEADER
                damaged.write_bytes(h.ljust(HEADER, b'\0') + body)
                invalid(inspect, damaged, True)

            reseal(dict(data, probeVersion=197))
            for s in (5, 6, 9, 15):
                if s != seconds:
                    reseal(dict(data, seconds=s))
            for section, word, low in [('trace', 11, 0), ('trace', 12, 0), ('trace', 13, 0),
                                       ('control', 12, 32), ('summary', 11, 0)]:
                for bit in range(low, 64):
                    sample = deepcopy(data)
                    sample[section][word] ^= 1 << bit
                    reseal(sample)
            if host:
                r = subprocess.run([host, 'stream-codes', damaged], capture_output=True)
                assert r.returncode and not r.stdout
            old = state

    invalid(check_stream_order, old, None, 15)
    assert frames == (7036 if complete else 24)
    print(f'Clock sweep: twelve points, {frames} frames, {frames*15360} codes, {rejected} corruptions or mixed pairs rejected')


if __name__ == '__main__':
    if not __debug__:
        raise SystemExit('requires Python assertions')
    import argparse
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("host", type=Path, nargs="?")
    parser.add_argument("--complete", action="store_true")
    args = parser.parse_args()
    run(args.root, args.host, args.complete)
