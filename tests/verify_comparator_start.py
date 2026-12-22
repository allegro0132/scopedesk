"""Cross-check simulated C++ pages and Swift reports with the Python table reader."""
from copy import deepcopy
import json
from pathlib import Path
import struct
import sys
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_comparator_start import decode, verify, validate
from tools.verify_launch import same


def run(binary, examples, profiles):
    assert __debug__
    tables = json.loads(profiles.read_bytes())
    reports = json.loads(examples.read_bytes())
    assert len(tables) == 2 and len(reports) == 282
    version = tables[0]['version']
    ids = ['0x1c8', '0x1c9']
    data = [validate(t, n, rid, version) for t, n, rid in zip(tables, 'AB', ids)]
    raw = binary.read_bytes()
    assert len(raw) == 128+28672+len(reports)*384 and data[0] == data[1] == raw[128:128+28672]
    errors = 0
    choices = set()
    for j, item in enumerate(reports):
        i = int(item['card'] == 'B')
        name = 'AB'[i]
        v = list(struct.unpack_from('<48Q', raw, 128+28672+384*j))
        info = decode(v, data[i], name, ids[i], version)
        assert same(item, info) and info['input'] == i
        fields = verify(item, data[i], name, ids[i], version)
        assert len(fields) == 22 and fields['ComparatorReturned'] == 1
        choices.add((info['key'], info['started'], v[9] & 0xffffffff))
        if j > 7 and j < 270:
            continue

        def reject(r, index=i, role=name):
            nonlocal errors
            try:
                verify(r, data[i], role, ids[index], version)
            except ValueError:
                errors += 1
            else:
                raise AssertionError((j, role, r['words']))

        assert v[11:13]==[0x2014800020000,0x400000020048]
        selected = v[9]&0xffffffff
        assert info['selectorStatus'] == [selected]*6+[selected if selected==0x20148 else selected^1]*3
        for old, base in ((233,0x10000), (234,0), (244,0)):
            prior=v.copy()
            prior[11:13]=[((base|0x148)<<32)|base,(0x4000<<32)|base|0x48]
            reject(dict(item,words=prior))
            prior[0]=(prior[0]&~0xffffffff) | (0x51600000+old-5)
            if selected==0x20148:
                prior[9]=(prior[9]&~0xffffffff)|base|0x148
            for field in range(25,34):
                prior[field]&=0xffffffff0000000f
            prior[39]-=9
            check=decode(prior,data[i],name,ids[i],old)
            assert check['started']==info['started'] and 'selectorStatus' not in check
        for field in range(25,34):
            for mask in (1<<24,1<<6):
                bad=v.copy()
                bad[field]^=mask
                try:
                    decode(bad,data[i],name,ids[i],version)
                except ValueError:
                    errors+=1
                else:
                    raise AssertionError('incorrect selector index or value')
        reject(dict(item,selectorStatus=info['selectorStatus'][:-1]))
        if v[9] & 0xffffffff == 0x47:
            for field, value in ((8, 0), (8, 0x4000), (9, 0x48), (10, 0x47), (10, 0x4000)):
                bad = v.copy()
                bad[field] = (bad[field] & ~0xffffffff) | value
                # Test the decoder, independent of JSON equality checks.
                try:
                    decode(bad, data[i], name, ids[i], version)
                except ValueError:
                    errors += 1
                else:
                    raise AssertionError((field, value))
            old = prior.copy()
            old[0] = (old[0] & ~0xffffffff) | (0x51600000 + 226 - 5)
            try:
                decode(old, data[i], name, ids[i], 226)
            except ValueError:
                errors += 1
            else:
                raise AssertionError('legacy 0x47')
        reject(item, 1-i)
        reject(item, role='AB'[1-i])
        reject(dict(item, words=v[:-1]))
        reject(dict(item, words=v+[0]))
        reject(dict(item, started=int(item['started'])))
        reject(dict(item, tableSHA256='0'*64))
        reject(dict(item, externalTriggerVerified=True))
        for field in ('cursorBytes', 'observationUS'):
            fake = deepcopy(item)
            fake[field][7] += 8
            reject(fake)
        for k in range(48):
            for val in (False, -1, 1 << 64, (1 << 64)-1):
                bad = v.copy()
                bad[k] = val
                reject(dict(item, words=bad))
        for k, word in [(6, v[7]), (9, 0x11df00010108), (12, 0x400000010008), (21, v[21]+(8<<32)),
                        (26, 0xc0300000005), (33, 0xc0100000005), (34, v[34]&0xffffffff),
                        (36, v[36]+1), (38, v[38]-1), (39, v[39]+1), (41, 4), (47, v[47]+8)]:
            bad = v.copy()
            bad[k] = word
            reject(dict(item, words=bad))
    assert choices == {(k, m, 0x47) for k in (33, 36) for m in (False, True)} | {(k, m, s) for k in range(1, 69) for m in (True, False) for s in (0x46, 0x20148)}
    print(f'Analog start audit: {len(reports)} offline trials, {errors} rejected changes')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 4:
        sys.exit('usage: python3 -B tests/verify_comparator_start.py INPUT.bin EXAMPLES.json TABLES.json')
    run(*map(Path, sys.argv[1:]))
