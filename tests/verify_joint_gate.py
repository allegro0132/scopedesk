"""Exercise native C++/Swift gate pages and ScopeDesk's seven-file session."""
from base64 import b64encode
from hashlib import sha256
from copy import deepcopy
import json
from pathlib import Path
import struct
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_joint_gate import verify, summary, verify_folder, validate, endpoint, same


def setup(binary, examples, profiles):
    tables = json.loads(profiles.read_bytes())
    reports = json.loads(examples.read_bytes())
    assert len(tables) == 2 and len(reports) == 272
    version = tables[0]['version']
    ids = ['0x1c8', '0x1c9']
    data = [validate(t, n, rid, version) for t, n, rid in zip(tables, 'AB', ids)]
    raw = binary.read_bytes()
    front = Path(str(binary)+'.setup').read_bytes()
    assert len(raw) == 57600+len(reports)*1024 and len(front) == 2*2944
    files = {}
    for i, name in enumerate('AB'):
        at = i*2944
        assert data[i] == raw[28800*i+128:28800*(i+1)]
        common = dict(card=name, registryID=ids[i], tableSHA256=sha256(data[i]).hexdigest())
        files[name+'-calibration'] = tables[i]
        files[name+'-adc-trim'] = dict(common, meta=list(struct.unpack_from('<16Q', front, at)))
        payload = front[at+256:at+2944]
        files[name+'-front'] = dict(common, test='front', passed=True, payload=b64encode(payload).decode(),
                                    sha256=sha256(payload).hexdigest(),
                                    meta=list(struct.unpack_from('<16Q', front, at+128)))
    for j, r in enumerate(reports):
        for i, item in enumerate(r['cards']):
            assert item['words'] == list(struct.unpack_from('<64Q', raw, 57600+1024*j+512*i))
    return version, ids, data, files, reports


def run(left, right):
    version, ids, data, files, reports = setup(*left)
    if right:
        other, names, cal, setup_b, listener = setup(*right)
        assert version == other and ids == names and data[0] != cal[1]
        data[1] = cal[1]
        files.update({k: v for k, v in setup_b.items() if k.startswith('B-')})
        for l, r in zip(reports, listener):
            l['cards'][1] = r['cards'][1]
    errors = 0
    choices = set()

    def denied(fn, *args):
        nonlocal errors
        try:
            fn(*args)
        except (ValueError, TypeError, KeyError):
            errors += 1
            return
        raise AssertionError('invalid comparator gate accepted')

    def reject(bad):
        denied(verify, bad, data, ids, version)

    with TemporaryDirectory() as scratch:
        root = Path(scratch)

        def write(name, value):
            (root/(name+'.json')).write_text(json.dumps(value))

        for name, value in files.items():
            write(name, value)
        for j, r in enumerate(reports):
            rows = verify(r, data, ids, version)
            assert all(len(x) == 27 and x['GateReady'] == x['GateReturned'] == 1 for x in rows)
            choices.add((r['key'], r['started'], rows[0]['GateEcho']))
            if j % 16 > 3 and j < 268:
                continue
            write('AB-gate', r)
            assert same(verify_folder(root, version), summary(r))
            reject(dict(r, waveformBytes=8))
            reject(dict(r, cards=r['cards'][::-1]))
            reject(dict(r, phaseVerified=True))
            reject(dict(r, started=int(r['started'])))
            reject(dict(r, lowDAC=r['lowDAC']+1))
            reject(dict(r, motionLatencyUS=0))
            denied(verify, r, data, ids[::-1], version)
            denied(verify, r, data, ids, version-1)
            for i in range(2):
                name = 'AB'[i]
                item = r['cards'][i]

                def check(w):
                    denied(endpoint, w, data[i], name, ids[i], version)

                v = item['words']
                check(v[:-1])
                check(v+[1])
                for k in range(64):
                    for n in (True, -1, 1 << 64, (1 << 64)-1):
                        bad = v.copy()
                        bad[k] = n
                        check(bad)
                for k, n in [(9, 0x11df00010148), (11, 0x45004800458100), (12, 0x120),
                             (15, 0), (19, (8 << 32)+v[19]), (25, 0xc0300000005), (31, 0),
                             (36, 1), (37, v[37]+1), (39, v[39]+1), (42, 2), (46, v[46]+4),
                             (50, v[49]-1), (55, v[54]+120000), (60, v[59]-1)]:
                    bad = v.copy()
                    bad[k] = n
                    check(bad)
                shifted = deepcopy(r)
                w = shifted['cards'][i]['words']
                for k in range(48, 64):
                    if w[k]:
                        w[k] += 1000000
                endpoint(w, data[i], name, ids[i], version)
                reject(shifted)
                mixed = deepcopy(r)
                mixed['cards'][i] = reports[j ^ 2]['cards'][i]
                reject(mixed)
                for field, n in [('tableSHA256', '0'*64), ('registryID', ids[1-i]),
                                 ('cursorBytes', [1]*9), ('started', not r['started'])]:
                    changed = deepcopy(r)
                    changed['cards'][i][field] = n
                    reject(changed)
        assert choices == {(k, b, e) for k in range(1, 69) for b in (True, False) for e in (0, 0x120)}
        for name, value in files.items():
            write(name, dict(value, registryID='0xabc'))
            denied(verify_folder, root, version)
            write(name, value)
        write('AB-gate', dict(reports[-1], phaseVerified=True))
        denied(verify_folder, root, version)
    print(f'Joint gate: {len(reports)} pairs, {errors} corruptions, independent calibration tables={bool(right)}')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) not in (4, 7):
        sys.exit('usage: verify_joint_gate.py DATA.bin PAIRS.json TABLES.json [B.bin PAIRS-B.json TABLES-B.json]')
    run(list(map(Path, sys.argv[1:4])), list(map(Path, sys.argv[4:])))
