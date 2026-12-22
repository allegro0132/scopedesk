"""Offline record range parity and field integrity checks."""
from copy import deepcopy
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_step_ranges import compare, span, summarize, verify


def mutations(value):
    if isinstance(value, dict):
        yield dict(value, extra=0)
        for key, child in value.items():
            bad = dict(value)
            del bad[key]
            yield bad
            for altered in mutations(child):
                yield dict(value, **{key: altered})
    elif isinstance(value, list):
        yield value + [0]
        for i, child in enumerate(value):
            for altered in mutations(child):
                yield value[:i] + [altered] + value[i+1:]
    elif type(value) is bool:
        yield not value
    elif isinstance(value, str):
        yield '!' + value
    else:
        yield value+1
        yield False


def check(host, file):
    shared = file.suffix == '.pxjoint'
    info = summarize(file, fixture=shared)
    if shared:
        pair = info['paired']
        count = info['records']
        assert count in (4, 8, 16)
        assert len(pair['intervals']) == count*(count-1)//2 and pair['fixture'] and not pair['relativeDelayVerified']
        try:
            summarize(file)
        except ValueError:
            pass
        else:
            raise AssertionError('a fixture passed as a live capture')
    raw = subprocess.run([host, 'step-ranges', file], check=True, capture_output=True, timeout=150).stdout
    rejected = 0
    with TemporaryDirectory() as d:
        report = Path(d, 'ranges.json')
        report.write_bytes(raw)
        verify(report, info)
        result = json.loads(raw)
        for altered in mutations(deepcopy(result)):
            try:
                compare(altered, info)
            except ValueError:
                rejected += 1
            else:
                raise AssertionError(altered)
        for bad in (raw.replace(b'{', b'{"card":"A",', 1), raw+b'{}', b'x'*65537):
            report.write_bytes(bad)
            try:
                verify(report, info)
            except ValueError:
                rejected += 1
            else:
                raise AssertionError('bad report')
        wrong = Path(d, 'not-a-recording.pxburst')
        wrong.write_bytes(raw)
        for name in (report, wrong):
            p = subprocess.run([host, 'step-ranges', name], capture_output=True, timeout=20)
            assert p.returncode > 0 and not p.stdout
    print(file.name, info['records'], 'steps', info['secondMinusFirstThresholdGroups']['valid'],
          'paired threshold positions,', rejected, 'altered range reports rejected')


if __name__ == '__main__':
    assert span([None, 7, None]) == dict(valid=1, missing=[1, 3])
    assert span([None]*4) == dict(valid=0, missing=[1, 2, 3, 4])
    assert span([4, 8, 8, 4]) == dict(valid=4, missing=[], minimum=dict(record=1, value=4),
                                      maximum=dict(record=2, value=8), spread=4)
    assert len(sys.argv) >= 3
    for f in sys.argv[2:]:
        check(sys.argv[1], Path(f))
