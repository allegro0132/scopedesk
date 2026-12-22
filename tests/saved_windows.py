"""Compare host window reports against complete captures and reject altered metadata."""
import argparse
from copy import deepcopy
import json
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_saved_windows import LIMIT, compare, expected, unique


def mutations(obj):
    if type(obj) is dict:
        for k, v in obj.items():
            yield {key: x for key, x in obj.items() if key != k}
            for changed in mutations(v):
                yield dict(obj, **{k: changed})
    elif type(obj) is list:
        yield obj[:-1]
        if len(obj)>1:
            yield obj[::-1]
        for i, v in enumerate(obj):
            for changed in mutations(v):
                yield obj[:i] + [changed] + obj[i+1:]
    elif type(obj) is bool:
        yield not obj
        yield int(obj)
    elif type(obj) is int:
        yield obj+1
        yield float(obj)
    elif type(obj) is str:
        yield obj+'1'
    else:
        raise AssertionError(type(obj))


def test(cli, path, fixture, output):
    want = expected(path, fixture)
    raw = subprocess.run([str(cli), 'record-windows', str(path)], stdout=subprocess.PIPE,
                         check=True, timeout=120).stdout
    assert 0<len(raw)<=LIMIT
    value = json.loads(raw, object_pairs_hook=unique)
    compare(value, want)
    if output:
        with (output/(path.name+'.json')).open('xb') as dst:
            dst.write(raw)
    count = 0
    for bad in mutations(value):
        try:
            compare(bad, want)
        except ValueError:
            count += 1
        else:
            raise AssertionError((path, 'accepted mutation', count))
    injected = deepcopy(value)
    injected['relativeDelayPS'] = 0
    try:
        compare(injected, want)
    except ValueError:
        count += 1
    else:
        raise AssertionError('unverified alignment accepted')
    n = sum(len(c['records']) for c in value['cards'])
    assert count>=10*n
    print(path.name, value['source'], n, 'saved windows,', count, 'altered fields refused')
    return n, count


def main():
    if not __debug__:
        sys.exit('requires Python assertions')
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('cli', type=Path)
    parser.add_argument('files', nargs='+', type=Path)
    parser.add_argument('--fixture', action='store_true')
    parser.add_argument('--output', type=Path)
    parser.add_argument('--reject', type=Path, nargs='+', default=[])
    args=parser.parse_args()
    rows=[test(args.cli, p, args.fixture, args.output) for p in args.files]
    for path in args.reject:
        assert path.is_file()
        run=subprocess.run([str(args.cli), 'record-windows', str(path)],
                           capture_output=True, timeout=120)
        assert run.returncode>0 and not run.stdout
    print(len(rows), 'files,', sum(n for n,_ in rows), 'saved windows,',
          sum(k for _,k in rows), 'changes and', len(args.reject), 'non-recordings rejected')


if __name__=='__main__':
    main()
