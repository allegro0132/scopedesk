"""Check the shared comparator's serial bus with the sender's archived table."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import sys

from verify_short_grid import MODES, rows, selectors
from tools.verify_calibration import validate


def verify(args):
    table = json.loads((args.archive / f'v{args.session}-A-calibration.json').read_bytes())
    image = validate(table, 'A', table['registryID'], args.session)
    traces = {}
    digests = {}
    if args.traces is not None:
        for mode in MODES:
            payload = (args.traces / f'trace-{mode}.json').read_bytes()
            doc = json.loads(payload)
            assert doc['selector'] == 10 and len(doc['boards']) == 2
            traces[mode] = doc
            digests[mode] = sha256(payload).hexdigest()
    controls, offsets, profiles = selectors(args, 'A', image, traces)
    profile = (1000, 20)
    zero, plus, minus = zip(*(offsets[profile, ch] for ch in range(2)))

    def dac(channel, code):
        assert 0 <= code < 65536
        return ((24 + channel) << 16) | code

    seen = set()
    serial = sha256()
    writes = 0
    for packet in rows(args.grid, 'normal', image):
        key, ch, rising, mv, high, low, *commands = map(int, packet.split())
        assert 1 <= key <= 68 and key not in seen
        seen.add(key)
        i, up, target, lo, hi, *reverse = controls[profile + (key,)]
        assert (ch, rising, mv) == (i, up, target)
        assert (high, low) == (dac(0, hi << 4), dac(1, lo << 4))
        start, finish = (minus, plus) if up else (plus, minus)
        expected = [dac(j, x) for j, x in enumerate(zero) if x != 32768]
        expected.extend(dac(j, x) for j, x in enumerate(start))
        expected.extend(dac(j, finish[j]) for j in (1 - i, i))
        expected.extend([dac(i, x) for x in (*reverse, start[i], finish[i])] * 3)
        expected.extend(dac(j, 32768) for j, x in enumerate(finish) if x != 32768)
        assert commands == expected, (key, commands, expected)
        writes += len(commands)
        serial.update(packet + b'\n')
    assert len(seen) == 68
    return dict(session=args.session, card='A', source='virtual', physicalInputsVerified=False,
                numericSHA256=sha256(image).hexdigest(), controlSHA256=serial.hexdigest(),
                rangeMV=1000, bandMHz=20, settings=len(seen), references=4*len(seen),
                biasWrites=writes, thresholdSettings=2*len(seen),
                profileSHA256=profiles[profile].hexdigest(), niPresetReplay=bool(traces),
                traceSHA256=digests)


if __name__ == '__main__':
    if not __debug__:
        sys.exit('assertions required')
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--session', type=int, required=True)
    for field in ['archive', 'planner', 'grid', 'traces']:
        parser.add_argument('--' + field, type=Path, required=field != 'traces')
    print(json.dumps(verify(parser.parse_args()), indent=2, sort_keys=True))
