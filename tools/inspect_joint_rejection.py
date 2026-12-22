"""Read a failed joint-input exchange without authorizing a capture or opening hardware."""
import argparse
import hashlib
import json
from pathlib import Path

if __package__:
    from .verify_joint_input import validate
else:
    from verify_joint_input import validate


STAGES = ('release', 'decode', 'request', 'counters', 'unmap',
          'expiry', 'save', 'reopen', 'pages', 'commit')


def distinct(items):
    result = dict(items)
    if len(result) != len(items):
        raise ValueError('duplicate key')
    return result


def explain(raw, *, fixture=False):
    if not 0 < len(raw) <= 1 << 20:
        raise ValueError('size')
    data = json.loads(raw, object_pairs_hook=distinct)
    fields = {'stage', 'choice', 'listener', 'origin', 'holdoff', 'format', 'accepted', 'evidence'}
    if (type(data) is not dict or set(data) != fields or data['accepted'] is not False or
            data['format'] != 'SD200JointRejection1' or data['stage'] not in STAGES or
            any(type(data[k]) is not int or not 0 <= data[k] < 1 << 32
                for k in ('choice', 'listener', 'origin', 'holdoff'))):
        raise ValueError('rejection envelope')
    s = data['evidence']
    if (not isinstance(s, dict) or type(fixture) is not bool or
            s.get('source') != ('fixture' if fixture else 'directDMA')):
        raise ValueError('source')
    words = []
    for name in 'ab':
        item = s.get(name)
        row = item.get('words') if type(item) is dict else None
        if (type(row) is not list or len(row) != 144 or
                any(type(x) is not int or x < 0 or x >= 1 << 64 for x in row)):
            raise ValueError('invalid word vector '+name)
        words.append(row)
    x, y = words
    mismatch = []
    expected = (('choice', x[13]), ('listener', y[12]))
    for k, value in expected:
        if data[k] != value:
            mismatch.append(k)
    for i, row in enumerate(words):
        if (row[0] >> 40 & 15)-1 != data['origin']:
            mismatch.append('AB'[i] + ' origin')
        if row[0] >> 48 & 15 != data['holdoff']:
            mismatch.append('AB'[i] + ' holdoff')
    if x[11] >= 2 or y[11] >= 2:
        check = 'requires full pages, no expiry'
    else:
        try:
            validate(s, fixture=fixture)
        except (ValueError, TypeError, AttributeError, KeyError, IndexError, OverflowError) as exc:
            check = str(exc)[:240]
        else:
            check = 'consistent expiry words'
    # Always return a rejection. The counter evidence and signed final
    # receipt could not be accepted together at collection time.
    return dict(accepted=False, stage=data['stage'], fixture=fixture, requestMismatch=mismatch,
                expiryInspection=check, counts=[x[11], y[11]],
                txEnabledUS=x[20]-x[19], stopReplyUS=x[60]-x[52] if x[60] else None,
                rxStopUS=y[63]-y[62] if y[63] else None,
                txActiveInput=hex(x[56] & 0xffffffff), txMuxReadback=hex(x[56] >> 32),
                txMuxCommand=hex(x[63] >> 32) if x[63] else None,
                txStateBefore=hex(x[55] & 0xffffffff), txStateAfter=hex(x[55] >> 32),
                rxStateBefore=hex(y[17] >> 32), rxStateAfter=hex(y[20] >> 32),
                polls=[x[40] >> 32, y[39] & 0xffffffff],
                sha256=hashlib.sha256(raw).hexdigest())


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('report', type=Path)
    ap.add_argument('--fixture', action='store_true')
    args = ap.parse_args()
    try:
        if not args.report.is_file() or args.report.is_symlink():
            raise ValueError('regular file required')
        with args.report.open('rb') as f:
            result = explain(f.read((1 << 20)+1), fixture=args.fixture)
    except (OSError, RecursionError, ValueError) as exc:
        ap.error(str(exc))
    print(json.dumps(result, indent=2, ensure_ascii=False))


if __name__ == '__main__':
    main()
