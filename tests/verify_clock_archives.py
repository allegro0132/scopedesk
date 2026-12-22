"""Compare the two saved clock entries with Swift and a recorded NI settings trace.

Run against already captured A+B sessions. The specified Swift test executable
decodes reports, without opening a local driver. The archive set must be for
the same two numeric tables as the reference.
"""
import argparse
from hashlib import sha256
import json
import math
from pathlib import Path
import struct
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_calibration import require, validate


def saved(path):
    require(path.is_file() and not path.is_symlink() and path.stat().st_size <= 4*1024*1024,
            'missing or oversized ' + path.name)
    return json.loads(path.read_bytes())


def check(report, session, version, card, index, reference):
    require(session['probeVersion'] == version and len(set(session['ids'])) == 2, 'session identity')
    raw = validate(report, card, session['ids'][index], version)
    digest = sha256(raw).hexdigest()
    require(digest == session['calibration'][card]['sha256'], 'calibration digest')
    slope, zero = struct.unpack_from('<fI', raw, 8120)
    require(math.isfinite(slope) and slope > 0 and 0 < zero < 65535, 'invalid phase table')
    step = math.floor(1e18 / slope + 0.5)
    require(0 < step < 2**32, 'phase resolution')
    pattern = raw[8120:8124][::-1].hex()
    require(reference == dict(slopeFloatBits=pattern, stepAS=step, tableSHA256=digest, zero=zero),
            'calibration differs from the selected NI reference')
    return f'{card} {digest} {zero} {step} {pattern}'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('executable', type=Path)
    parser.add_argument('archive', type=Path)
    parser.add_argument('reference', type=Path)
    parser.add_argument('versions', type=int, nargs='+')
    args = parser.parse_args()
    reference = saved(args.reference)
    require(len(set(args.versions)) == len(args.versions) and reference['probeVersion'] in args.versions,
            'include the reference session once')
    require(reference['hardwareWrites'] == 0 and reference['source'] == 'emulatedSettings' and
            reference['lookupOrder'] == [127, 38, 37] and reference['automaticDAC'] == 65535 and
            not reference['phaseApplied'] and not reference['synchronized'], 'unexpected NI reference')
    for v in args.versions:
        directory = args.archive / f'verified-v{v}'
        require(directory.is_dir() and not directory.is_symlink(), 'invalid archive directory')
        session = saved(directory / f'v{v}-session.json')
        paths = [directory / f'v{v}-{c}-calibration.json' for c in 'AB']
        expected = [check(saved(paths[i]), session, v, c, i, reference['cards'][c])
                    for i, c in enumerate('AB')]
        result = subprocess.run([args.executable.resolve(), '--clock', *paths], text=True,
                                stdout=subprocess.PIPE, check=True, timeout=30)
        require(result.stdout.splitlines() == expected, 'Swift phase mismatch ' + str(v))
    print('Verified', len(args.versions), 'pairs of clock tables through Swift, Python and NI reference')


if __name__ == '__main__':
    main()
