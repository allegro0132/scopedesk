"""Compare a native host's offline CSV against complete, independently parsed files."""
import argparse
import copy
import json
from pathlib import Path
from subprocess import run, PIPE
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_trigger_list import compare, expected, packets
from tools.verify_reference_time import compare as compare_json, unique, virtual_bindings


def reject(f, *args):
    try:
        f(*args)
    except ValueError:
        return 1
    raise AssertionError('unexpectedly accepted trigger data')


def check(cli, path, fixture):
    evidence = {}
    want = expected(path, fixture, origin=evidence)
    output = run([cli, 'record-origin', path], check=True, stdout=PIPE)
    parsed = json.loads(output.stdout, object_pairs_hook=unique)
    compare_json(parsed, evidence)
    changes = 0
    for obj in [None, 'provenance']:
        for key in (parsed if obj is None else parsed[obj]):
            mutated = copy.deepcopy(parsed)
            changed = mutated if obj is None else mutated[obj]
            changed[key] = None
            changes += reject(compare_json, mutated, evidence)
    for key in ('hardwareVerified', 'simulated'):
        mutated = copy.deepcopy(parsed)
        mutated['provenance'][key] = not parsed['provenance'][key]
        changes += reject(compare_json, mutated, evidence)
    if 'simulation' == evidence['provenance']['displayOrigin']:
        mutated = copy.deepcopy(parsed)
        mutated['provenance']['displayOrigin'] = 'directDMA'
        changes += reject(compare_json, mutated, evidence)
    result = run([cli, 'trigger-list', path], check=True, stdout=PIPE)
    report = result.stdout
    compare(report, want)
    lines = report.splitlines(keepends=True)
    denied = changes
    for altered in (report+b'\n', report[:-1], b' '+report, b''.join(lines[:-1]),
                    report+lines[-1], b''.join([*lines[1:], lines[0]])):
        denied += reject(compare, altered, want)
    if len(want) > 1:
        denied += reject(compare, b''.join([*lines[:-2], lines[-1], lines[-2]]), want)
    for i, line in enumerate(lines[1:], 1):
        fields = line[:-1].split(b',')
        for col, field in enumerate(fields):
            changed = fields.copy()
            changed[col] = b'' if field else b'0'
            denied += reject(compare, b''.join([*lines[:i], b','.join(changed)+b'\n', *lines[i+1:]]), want)
    print(path.name, len(want), 'events', denied, 'changes rejected', flush=True)
    return len(want), denied


def rejected(cli, path):
    for command in ('trigger-list', 'record-origin'):
        p = run([cli, command, path], stdout=PIPE, stderr=PIPE)
        if p.returncode != 1 or p.stdout or not p.stderr:
            raise AssertionError('invalid recording emitted partial output or crashed')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('cli', type=Path)
    parser.add_argument('--fixture', nargs='+', type=Path, default=[])
    parser.add_argument('--direct', nargs='+', type=Path, default=[])
    parser.add_argument('--reject', nargs='+', type=Path, default=[])
    args = parser.parse_args()
    for card, expected_id in zip('AB', ('0x1c8', '0x1c9')):
        for registry in ('0x1c8', '0x1c9', '0x100001404', '0x100001405'):
            for ids in (None, ['0x111', '0x112'], ['0x111', '0x113'], ['0x112', '0x111']):
                for tag in ('directDMA', 'fixture'):
                    record = dict(table=dict(card=card, registryID=registry), bindings=ids, source=tag)
                    match = tag=='directDMA' and registry==expected_id and ids==['0x111','0x112']
                    if virtual_bindings(record) != match:
                        raise AssertionError('incomplete simulator identity')
    paths = args.fixture + args.direct
    if not paths:
        parser.error('supply recordings')
    cases = [check(args.cli, path, path in args.fixture) for path in paths]
    for path in args.reject:
        rejected(args.cli, path)
        reject(expected, path)
    with tempfile.TemporaryDirectory() as folder:
        original = min(paths, key=lambda path: path.stat().st_size)
        copy = Path(folder)/original.name
        data = original.read_bytes()
        for blob in (data[:64], data[:-1], data[:-1]+bytes([data[-1]^1])):
            copy.write_bytes(blob)
            rejected(args.cli, copy)
            reject(expected, copy, original in args.fixture)
    # A local reference has no TDC word and can exceed double precision.
    # Keep both last bits even when crossing the 2^53 boundary.
    start = 2**53-33
    raw = [0]*32 + [tag*2**61+start+offset for tag, offset in
                     ((2, 0), (3, 31), (7, 31), (4, 4096), (2, 2000), (3, 9002), (7, 9002), (4, 4096))]
    if packets(raw, 2, True) != [(start, start+31, None), (start+2000, start+9002, None)]:
        raise AssertionError('lost integer timestamp')
    totals = list(map(sum, zip(*cases)))
    print('Trigger list:', len(paths), 'archives,', totals[0], 'references,', totals[1],
          'changed reports rejected,', len(args.reject)+3, 'ineligible recordings refused')


if __name__ == '__main__':
    main()
