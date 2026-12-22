"""Compare raw C++ reports, persisted Swift pairs and a separate decoder.

This is fixture-only. The test changes headers, bodies and both digests
together so a checksum failure cannot hide a protocol validation bug.
"""
from copy import deepcopy
from hashlib import sha256
import json
from pathlib import Path
import struct
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_duo import encoded, verify, no_start, receipt_path
from tools.verify_duo_clock import evaluate
from tools.verify_levels import same
from tools.verify_ring import LIMITS, FLOW_EDGES, FRAME, HEADER, inspect, inspect_no_start
from tools.verify_stream_levels import read, read_start

raw, replay = map(Path, sys.argv[1:3])
seconds = int(sys.argv[3]) if len(sys.argv)>3 else 20
full = int(sys.argv[4]) if len(sys.argv)>4 else 1042
assert seconds in (20, 150, 900) and full in (65, LIMITS[seconds], 8742)
def logical(n):
    return n if seconds!=900 else n-3*sum(n>=begin+4 for begin,_ in FLOW_EDGES)
rejected = total = 0
tables = [(raw/(name+'-setup.bin')).read_bytes()[128:28800] for name in 'AB']


def reject(f, *args, **kwargs):
    global rejected
    try:
        f(*args, **kwargs)
    except (ValueError, TypeError, KeyError):
        rejected += 1
    else:
        raise AssertionError(('accepted invalid pair', rejected))


def check_wire(name, stage, frames, report, fields):
    assert report["seconds"]==seconds and fields["RingLimit"]==LIMITS[seconds]
    contents = (raw/(name+'-'+stage+'.bin')).read_bytes()
    start = (FRAME-16)*frames
    assert len(contents) == start + 424 + 512 + 112
    live = struct.unpack_from('<32Q', contents, start+424)
    closed = struct.unpack_from('<32Q', contents, start+424+256)
    assert live[29]>>48 == positions[name=='B']
    assert live[29]&0xff000000 == {20: 0, 150: 1, 900: 2}[seconds]<<24
    assert tuple(report['sharedStart']['words']) == closed
    assert live[31] == 0 and live[25] & 0xffffffff == 0xffffffff and live[29] ^ closed[29] == 64
    assert all(live[k] == closed[k] for k in range(32) if k not in (25, 29, 31))
    assert fields['RingTickets'] == frames+1 and fields['RingStartPulse'] == 0
    assert fields['RingStartClosed'] == fields['RingStartReady'] == fields['RingDuo'] == 1
    assert fields['RingStartPins'] == 127 and fields['RingStart'] == closed[0] >> 32
    if frames:
        with (replay/stage/(name+'.pxstream')).open('rb') as f:
            f.seek(HEADER)
            for j in range(frames):
                block = f.read(FRAME)
                assert block[:-16] == contents[j*(FRAME-16):(j+1)*(FRAME-16)]
                assert struct.unpack_from('<II', block, 40) == (j, fields['RingStart'])
            assert not f.read(1)
    else:
        assert fields['RingNoStart'] == 1 and fields['StreamReady'] == fields['StreamCompleted'] == 0
        assert not (replay/stage/(name+'.pxstream')).exists()


def try_changes(folder, records, doc, quiet):
    target = folder/('AB-no-start.json' if quiet else 'AB.pxduo')
    check = no_start if quiet else verify
    with TemporaryDirectory() as root:
        path = Path(root)/target.name
        originals = [] if quiet else [(folder/(n+'.pxstream')).read_bytes() for n in 'AB']

        def emit(rs=records, index=doc, alter=None):
            manifest = deepcopy(index)
            if quiet:
                manifest['cards'] = rs
            for i, report in enumerate(rs):
                card = 'AB'[i]
                r = deepcopy(report)
                if quiet:
                    (path.parent/(card+'-no-start.json')).write_bytes(encoded(r))
                    continue
                body = bytearray(originals[i][HEADER:])
                if alter == i:
                    struct.pack_into('<I', body, FRAME+44, 0x5160b440+i)
                r['sha256'] = sha256(body).hexdigest()
                header = encoded(r)
                header_hash = sha256(header)
                assert len(header)+48 <= HEADER
                manifest['reportSHA256'][i] = header_hash.hexdigest()
                manifest['frameSHA256'][i] = r['sha256']
                data = originals[i][:8] + len(header).to_bytes(8, 'little') + header_hash.digest() + header
                (path.parent/(card+'.pxstream')).write_bytes(data.ljust(HEADER, b'\0')+body)
            path.write_bytes(encoded(manifest))

        def fails():
            reject(check, path, fixture=True, tables=tables)

        emit()
        check(path, fixture=True, tables=tables)
        reject(check, path)
        for i in (0, 1):
            for field in (1000,0xd001,2000):
                rows=deepcopy(records)
                f=rows[i]['front']['fields']
                if f['RingFrontKey']==field:
                    continue
                f['RingFrontKey']=field
                emit(rows)
                fails()
            for duration in (20,150,900):
                if duration==seconds:
                    continue
                rows=deepcopy(records)
                rows[i]['seconds']=duration
                emit(rows)
                fails()
            rows=deepcopy(records)
            rows[i]['sharedStart']['words'][29] ^= 1<<24
            emit(rows)
            fails()
            for j in range(32):
                rows = deepcopy(records)
                rows[i]['sharedStart']['words'][j] = 2**64-1
                emit(rows)
                fails()
            for field in ('Gate', 'Level', 'Key', 'Writes', 'AtArm', 'WaitUS', 'Commands', 'Ready'):
                rows = deepcopy(records)
                rows[i]['front']['fields']['RingFront'+field] ^= 1
                emit(rows)
                fails()
            for part, j in [('summary', 10), ('trace', 11), ('control', 2)]:
                rows = deepcopy(records)
                rows[i][part][j] ^= 1
                emit(rows)
                fails()
            for key in ('pairedArm', 'sharedStart', 'front'):
                rows = deepcopy(records)
                del rows[i][key]
                emit(rows)
                fails()
            if not quiet:
                emit(alter=i)
                fails()
        wrong = deepcopy(records)
        wrong[1]['front']['binding'] = wrong[0]['front']['binding']
        emit(wrong)
        fails()
        changed = deepcopy(doc)
        if quiet:
            changed['waveformBytes'] = 8
        else:
            changed['timing']['start']['pulses'] = 1
        emit(index=changed)
        fails()
        emit()
        conflict = path.parent / ('B.pxstream' if quiet else 'A-no-start.json')
        conflict.symlink_to('not-present')
        fails()
        conflict.unlink()
        if quiet:
            reject(inspect_no_start, path.parent/'A-no-start.json', True)
        else:
            reject(inspect, path.parent/'B.pxstream', True)


loaded=sys.argv[5:]==['--loaded']
held=loaded or sys.argv[5:]==['--held']
positions=(1430,2761) if loaded else (406,713) if held else (0,0)
relative=held or sys.argv[5:]==['--level']
stepped=sys.argv[5:]==['--step']
assert relative or stepped or not sys.argv[5:]
for stage, key, frames in [('short', 5524 if relative else 33, 3), ('quiet', 6907 if relative else 68, 0),
                           ('full', 7289 if relative else 2, full)]:
    if stepped:
        assert seconds==20 and full==1042
        key=0x2044 if stage=='full' else 0x2001
    folder = replay/stage
    quiet = not frames
    path = folder/('AB-no-start.json' if quiet else 'AB.pxduo')
    check = no_start if quiet else verify
    audit = check(path, fixture=True, tables=tables)
    assert audit['codeCount'] == logical(frames) * 3840 * 8 and audit['retainedBytes'] == audit['codeCount'] * 2
    total += audit['codeCount']
    edge = read_start(path, fixture=True)
    assert same(json.loads((folder/'start-levels.json').read_bytes()), edge)
    assert edge['card'] == 'A' and edge['expired'] == quiet and not edge['voltageVerified']
    akey=audit['cards']['A']['fields']['RingFrontKey']
    if relative:
        assert akey>>16 == positions[0]
        assert audit['cards']['B']['fields']['RingFrontKey']>>16 == positions[1]
        akey &= 65535
        assert edge['tag'] == 0x10000000 | akey<<12 | (key&4095)
        assert edge['comparator']['input'] == key&1
        assert edge['levelUV']==dict(short=125,quiet=11250000,full=-8750000)[stage]
        assert edge['comparator']['requestedHysteresisMV']==dict(short=.5,quiet=2500.,full=5000.)[stage]
    else:
        if stepped:
            assert akey==1000 and edge['tag']==0x5160bc00|(key&255)
        role=0x5160bc00 if stepped else 0x5160ba00 if akey==1000 else 0x31000000 | (akey<<8)
        assert edge['tag'] == role | (key&255) and edge['comparator']['input'] == (key-1) & 1
    if quiet:
        doc = audit['noStart']
        assert doc['waveformBytes'] == 0 and not doc['phaseVerified'] and doc['comparatorKey'] == key
        reports = doc['cards']
    else:
        doc = audit['index']
        assert doc['format'] == 'SD200U03' and doc['stoppedEarly'] == (frames < LIMITS[seconds])
        timing = doc['timing']
        assert timing['triggerShared'] and not timing['phaseVerified'] and timing['windowsPerCard'] == frames
        assert timing['start']['comparatorKey'] == key and timing['start']['pulses'] == 0
        reports = [inspect(folder/(name+'.pxstream'), True, paired=True)[0] for name in 'AB']
        if stepped:
            assert not (folder/'levels.json').exists()
            reject(read, path, fixture=True)
            assert 60000<=reports[0]['sharedStart']['words'][27]>>40<100000
            assert reports[0]['sharedStart']['words'][28]>>41>=30000
        else:
            levels = read(path, fixture=True)
            assert same(json.loads((folder/'levels.json').read_bytes()), levels)
            assert levels[0]['start'] == edge and 'start' not in levels[1]
        clock = evaluate(path, True)
        assert clock['triggerShared'] and not clock['phaseVerified'] and not clock['synchronized']
    for k, name in enumerate('AB'):
        check_wire(name, stage, frames, reports[k], audit['cards'][name]['fields'])
    token = '4E2E0908-FBEB-4BB2-AD14-7E15647B0E19'
    local = Path('/test/Library/Application Support/ScopeDesk/SD200')/token/path.name
    version = reports[0]['probeVersion']
    reply = dict(applicationVersion=version, transport='inProcess', action='duo-front', card='AB',
                 sessionID=token, file=str(local), sections=[] if quiet else ['A', 'B'],
                 pagesPerSection=(logical(frames)+31)//32)
    reply['noStart' if quiet else 'index'] = doc
    assert receipt_path(reply, version, False) == local
    reject(receipt_path, dict(reply, action='duo'), version, False)
    if stage != 'full':
        try_changes(folder, reports, doc, quiet)
assert total == (logical(full)+3)*30720
print('Analog paired stream:', total, 'ADC codes, two tables, one expiry and', rejected, 'rejections')
