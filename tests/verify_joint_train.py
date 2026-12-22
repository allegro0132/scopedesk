"""Exercise the long shared comparator files with independent metadata checks."""
from copy import deepcopy
from pathlib import Path
import json
import mmap
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools import verify_joint_burst as train, verify_paired as pair, package_paired as export


def check(path, n, audit=None):
    assert n in (8, 16)
    sig = b'SD200J05' if n == 8 else b'SD200J06'
    assert path.stat().st_size == pair.HEADER + 106*n*pair.PAGE
    with path.open('rb') as fp:
        raw = fp.read(pair.HEADER)
        assert raw[:8] == sig
        doc = pair.header(raw, burst=True)
        fp.seek(0)
        kept = [] if audit else None
        report = pair.verify(fp, fixture=True, retain=kept)
        if audit:
            assert 0 < audit.stat().st_size <= 65536
            index = json.loads(audit.read_bytes(), object_pairs_hook=export.unique)
            with mmap.mmap(fp.fileno(), 0, access=mmap.ACCESS_READ) as data:
                expected = export.metadata(path, data, report, kept)
            export.match(index, dict(expected, parts=[]), 'long train step audit')
            assert len(index['internalSteps']) == 2*n
            assert index['paired']['skewVerified'] is False
            kept.clear()
    source = doc['source']
    x, y = [source[k]['words'] for k in 'ab']
    version = report['version']
    span = (1 << 29)//n
    assert version >= 264 and report['recordsPerCard'] == n and report['armsPerCard'] == 1
    assert len(x) == len(y) == (228 if n == 8 else 364)
    assert x[4] == y[4] == span and x[9] == y[9] == 53*n
    assert report['triggerChoice'] == (4 if n == 8 else 65)
    assert report['internalStep'] and not any(report[k] for k in (
        'physicalChannelsVerified', 'calibrated', 'externalInputs', 'timebaseVerified', 'relativeDelayVerified'))
    assert len(report['intervals']) == n*(n-1)//2 and report['equalSpacing']
    assert report['transferOrder'] == ['B', 'A']
    left, right = report['masterWindowsUS']
    assert 0 < right[0] < right[1] < left[0] < left[1]
    failures = 0

    def rejects(f, *args, **kwargs):
        nonlocal failures
        try:
            f(*args, **kwargs)
        except ValueError:
            failures += 1
            return
        raise AssertionError(f.__name__)

    for k in pair.STEP_FILES:
        if k != sig:
            rejects(pair.header, k + raw[8:], burst=True)
    rejects(pair.header, raw)
    rejects(train.validate_header, doc, False, pair.listener_front, n)
    for other in (2, 4, 8, 16):
        if other != n:
            rejects(train.validate_header, doc, True, pair.listener_front, other)

    # Damage each word separately. Recalculate no timestamps or assertions
    # from the sibling record. This catches fields silently ignored on replay.
    for data in x, y:
        for i, old in enumerate(data):
            data[i] = (1 << 64)-2
            rejects(train.validate_header, doc, True, pair.listener_front, n)
            data[i] = old
    finish, trace = 64+2*n, 120+2*n
    visits = trace+5*n+6
    assert report['listenerWaitPolls'] == y[visits:visits+n]
    assert len(report['listenerWaitPolls']) == n
    assert not any(y[visits+n:-2])
    t = y[finish+3]
    for i in range(n):
        assert y[64+2*i] < t
        assert y[trace+i*4+1] >> 61 == 3
        assert x[84+12*n+i*5] >> 61 == 2
    # A consecutive difference of one tick can accumulate into a
    # multi-tick mismatch, even when all adjacent intervals look fine.
    moved = deepcopy(doc)
    words = moved['source']['b']['words']
    for i in range(n):
        for j in range(3):
            words[trace+4*i+j] += i
    rejects(train.validate_header, moved, True, pair.listener_front, n)
    near = deepcopy(doc)
    words = near['source']['b']['words']
    for j in range(3):
        words[trace+4+j] += 1
    witness = train.validate_header(near, True, pair.listener_front, n)[0]
    assert sum(row['ticksA'] != row['ticksB'] for row in witness['intervals']) == n-1
    assert witness['intervalDeltaTicks'] == 0 and not witness['equalSpacing']
    assert train.validate_header(doc, True, pair.listener_front, n)[0]['intervals'] == report['intervals']
    tables = report['tableSHA256']
    key = report['triggerChoice']
    token = '9577617F-13B1-497F-B4D8-39F5796CB38B'
    target = Path('/Users/test/Library/Application Support/ScopeDesk/SD200') / token / 'AB.pxjoint'
    receipt = dict(applicationVersion=version, transport='inProcess', action='joint-burst', card='AB',
                   sessionID=token, file=str(target), sections=[f'AB{i+1}' for i in range(n)], pagesPerSection=22,
                   referencePage=11, groupsPerSection=2639936, tableSHA256=tables[0], receiverTableSHA256=tables[1],
                   triggerChoice=key, intervalDeltaTicks=0, intervals=witness['intervals'])
    assert pair.receipt_path(receipt, version, tables) == target
    rejects(pair.receipt_path, dict(receipt, applicationVersion=263), 263, tables)
    rejects(pair.receipt_path, dict(receipt, sections=receipt['sections'][1:]), version, tables)
    for row in receipt['intervals']:
        for k in ('first', 'last', 'ticksA', 'ticksB'):
            row[k] += 1
            rejects(pair.receipt_path, receipt, version, tables)
            row[k] -= 1
    for i, summary in enumerate(report['summaries']):
        assert summary['pages'] == 53*n and summary['seams'] == 687*n and summary['anchors'] == n
        assert summary['retainedBytes'] == 21119488*n and len(summary['dataSHA256']) == n
        reads = summary['physicalReads']
        states = pair.registry(i, reads, key, 1000, version, burst=True, steps=n)
        assert states['JointChoice'] == (0 if i else key)
        assert states['JointBurstCount'] == n and states['JointFrames'] == 689*n
        assert states['JointEventBytes'] == n*(32 if i else 40)
        for other in (689*n-1, 692*n+1):
            rejects(pair.registry, i, other, key, 1000, version, burst=True, steps=n)
        rejects(pair.registry, i, reads, key, 1000, 263, burst=True, steps=n)
        rejects(pair.registry, i, reads, key, 1000, version, burst=True)
    print(f'Joint train {n} slots, {n*106} pages, {n*(n-1)//2} intervals, {failures} rejected mutations')


if __name__ == '__main__':
    assert len(sys.argv) in (3, 4)
    check(Path(sys.argv[1]), int(sys.argv[2]), Path(sys.argv[3]) if len(sys.argv)==4 else None)
