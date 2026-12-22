"""Reject damaged double-card comparator recordings without any device I/O."""
from copy import deepcopy
from hashlib import sha256
from io import BytesIO
from itertools import permutations
from pathlib import Path
from struct import pack
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools import verify_joint_burst as steps, verify_paired as joint
from tools.verify_edge_record import event_payload
from tools.verify_full_analog import PAGE


def main(path, alternate):
    assert path.stat().st_size == joint.BURST_SIZE == 212497408
    with path.open('rb') as file:
        report = joint.verify(file, True)
        file.seek(0)
        header = file.read(joint.HEADER)
        doc = joint.header(header, burst=True)
    assert report['armsPerCard'] == 1 and report['recordsPerCard'] == 4
    assert report['spacingTicks'][0] == report['spacingTicks'][1] and report['equalSpacing']
    chosen = 4 if alternate else 33
    assert report['triggerChoice'] == chosen and report['transferOrder'] == ['B','A']
    assert (report['triggerInput'], report['rising'], report['levelMV']) == (
        ('A1', False, -40) if alternate else ('A0', True, 0))
    assert not report['relativeDelayVerified'] and not report['externalInputs']
    assert all(row['pages'] == 212 and row['seams'] == 2748 and row['anchors'] == 4
               and len(row['deltas']) == 4 and row['retainedBytes'] == 84477952
               for row in report['summaries'])
    assert len(report['intervals']) == 6
    rejected = 0

    def reject(label, function, *args, **kwargs):
        nonlocal rejected
        try:
            function(*args, **kwargs)
        except ValueError:
            rejected += 1
            return
        raise AssertionError('unexpected success: '+str(label))

    def check(source):
        return steps.validate_header(source, True, joint.listener_front)

    sender = doc['source']['a']['words']
    raw = sender[100:158]
    assert [w>>61 for w in raw[38:41]] == [5,7,3]
    elapsed = sender[45]>>32
    reject('ordinary sender', event_payload, raw, records=4, burst_us=elapsed)
    expected = event_payload(raw, records=4, burst_us=elapsed, local_steps=True)
    ordered = list(raw)
    for j in range(4):
        i = 32+5*j
        block = {q>>61:q for q in raw[i:i+5]}
        ordered[i:i+5] = [block[k] for k in (2,3,7,5,4)]
    assert event_payload(ordered, records=4, burst_us=elapsed) == expected
    for j in range(4):
        i = 32+5*j
        old, current = 0, 0
        for block in permutations(ordered[i:i+5]):
            candidate = ordered[:i]+list(block)+ordered[i+5:]
            for enabled in (False, True):
                try:
                    decoded = event_payload(candidate, records=4, burst_us=elapsed, local_steps=enabled)
                except ValueError:
                    continue
                assert decoded == expected
                old += not enabled
                current += enabled
        assert (old, current) == (6, 10)
        early = deepcopy(doc)
        a = early['source']['a']['words']
        k = 132+5*j
        a[k+1], a[k+4] = a[k+4], a[k+1]
        reject('early source stop', check, early)
        mixed = deepcopy(doc)
        b = mixed['source']['b']['words']
        k = 128+4*j
        b[k+1], b[k+2] = b[k+2], b[k+1]
        reject('digital mirror before reference', check, mixed)
    reject('no burst context', joint.header, header)
    reject('fixed input header', joint.header, header, fixed=True)
    reject('provenance', steps.validate_header, doc, False, joint.listener_front)
    for card in 'ab':
        w = doc['source'][card]['words']
        for index in range(len(w)):
            altered = deepcopy(doc)
            altered['source'][card]['words'][index] = (1 << 64)-2
            reject((card, index), check, altered)
        for name in ('front','trim','table'):
            altered = deepcopy(doc)
            altered['source'][card][name] = doc['source']['a' if card=='b' else 'b'][name]
            reject((card, name), check, altered)
        altered = deepcopy(doc)
        altered['source'][card]['words'][0] = (0x5160f204<<32) | (w[0]&steps.MASK)
        reject('input expiry', check, altered)

    # A gradient of one tick per adjacent interval breaks the 1-to-3
    # and 1-to-4 guard. Moving only the second reference by one is valid.
    def moved(adjustments):
        altered = deepcopy(doc)
        for k, amount in enumerate(adjustments):
            for channel in range(3):
                altered['source']['b']['words'][128+4*k+channel] += amount
        return check(altered)[0]

    reject('non-adjacent drift', moved, (0,1,2,3))
    near = moved((0,1,0,0))
    assert not near['equalSpacing'] and near['intervalDeltaTicks'] == 0
    assert sum(row['ticksA'] != row['ticksB'] for row in near['intervals']) == 3
    w = doc['source']['b']['words']
    reject('implicit deadline', event_payload, w[96:154], routed=True, records=4)
    reject('wrong route', event_payload, w[96:154], shared_burst=True, records=4)
    reject('wrong count', event_payload, w[96:154], shared_burst=True, routed=True)
    reject('mixed contexts', event_payload, w[96:154], shared_burst=True, routed=True,
           records=4, counter_us=40000)
    # Exercise the same immutable path and scalar receipt shape as the host.
    token = '9577617F-13B1-497F-B4D8-39F5796CB38B'
    target = Path('/Users/test/Library/Application Support/ScopeDesk/SD200') / token / 'AB.pxjoint'
    tables = report['tableSHA256']
    version = report['version']
    receipt = dict(applicationVersion=version, transport='inProcess', action='joint-burst', card='AB',
                   sessionID=token, file=str(target), sections=['AB1','AB2','AB3','AB4'], pagesPerSection=22,
                   referencePage=11, groupsPerSection=2639936, tableSHA256=tables[0], receiverTableSHA256=tables[1],
                   triggerChoice=chosen, intervalDeltaTicks=0, intervals=near['intervals'])
    assert joint.receipt_path(receipt, version, tables) == target
    for i in range(6):
        for k in ('first','last','ticksA','ticksB'):
            changed = deepcopy(receipt)
            changed['intervals'][i][k] += 1
            reject(k, joint.receipt_path, changed, version, tables)
    for k, v in [('intervals',[]), ('action','joint'), ('card','A'), ('triggerChoice',69),
                 ('sections',['AB1','AB2']), ('intervalDeltaTicks',1), ('transport','process')]:
        reject(k, joint.receipt_path, dict(receipt, **{k:v}), version, tables)
    for i in (0, 1):
        n = report['summaries'][i]['physicalReads']
        p = joint.registry(i,n,chosen,1000,version,burst=True)
        assert p['JointChoice'] == (0 if i else chosen)
        assert p['JointBurstCount']==4 and p['JointFrames']==2756 and p['JointPages']==212
        assert p['JointEventBytes'] == (128 if i else 160)
        for args in ((2755,33,1000,version), (2769,33,1000,version), (n,69,1000,version), (n,34,1000,255), (n,None,1000,version),
                     (n,33,2000,version), (n,33,1000,199)):
            reject(args, joint.registry, i, *args, burst=True)

    def header_for(data):
        encoded = joint.canonical(data)
        prefix = b'SD200J03' + pack('<Q',len(encoded)) + sha256(encoded).digest() + encoded
        return prefix + bytes(joint.HEADER-len(prefix))

    assert header == header_for(doc)
    altered = deepcopy(doc)
    altered['source']['b']['words'][75] = altered['source']['a']['words'][24]
    reject('overlapping master envelope', check, altered)
    with path.open('rb') as file:
        # First frame, last page of a slot, card boundary, and last page.
        for page in (0,52,211,212,423):
            file.seek(0)
            prefix = file.read(joint.HEADER + page*PAGE)
            bad = bytearray(file.read(PAGE))
            bad[128] ^= 0x40
            # Supply the untouched tail, so rejection cannot be caused by a short input.
            with BytesIO() as archive:
                archive.write(prefix)
                archive.write(bad)
                archive.write(file.read())
                archive.seek(0)
                reject('frame marker', joint.verify, archive, True)
    print('Four shared comparator references, six intervals and', rejected, 'independent evidence checks passed')


if __name__ == '__main__':
    assert len(sys.argv) == 2 or sys.argv[2:] == ["--alternate"]
    main(Path(sys.argv[1]), len(sys.argv) == 3)
