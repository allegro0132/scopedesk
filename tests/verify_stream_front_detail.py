"""Compare stream sidecars, table settings, FIFO columns and their original bindings."""
import argparse
from base64 import b64decode, b64encode
import copy
import json
from pathlib import Path
from shutil import copyfile
import subprocess
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_front_detail import compare, stream
from tools.verify_duo import encoded


def host(exe, record, expected):
    if not exe:
        return
    p = subprocess.run([exe, 'front-detail', record], capture_output=True, timeout=240)
    if expected is None:
        assert p.returncode > 0 and not p.stdout, (record,p.returncode,p.stdout[:80])
    else:
        assert p.returncode == 0, (record, p.stderr[:180])
        compare(json.loads(p.stdout), expected)


def broken(exe, record):
    try:
        stream(record,True)
    except (ValueError,OSError,KeyError,TypeError):
        host(exe,record,None)
        return
    raise AssertionError('damaged sidecar accepted')


def mutated(exe, source):
    pair = source.suffix == '.pxduo'
    paths = ['A.pxstream','A-front.json'] + (['B.pxstream','B-front.json','AB.pxduo'] if pair else [])
    with TemporaryDirectory() as d:
        root = Path(d)
        record = root/source.name
        for name in paths:
            f = source.parent/name
            assert f.stat().st_size <= 2 << 20 and not f.is_symlink()
            copyfile(f, root/name)
        if pair:
            broken(exe,root/'A.pxstream')
        target = root/('B-front.json' if pair else 'A-front.json')
        raw = target.read_bytes()
        original = json.loads(raw)
        changed = target.with_name('other.json')
        target.rename(changed)
        broken(exe,record)
        target.symlink_to(changed)
        broken(exe,record)
        target.unlink()
        if pair:
            copyfile(root/'A-front.json',target)
            broken(exe,record)
        target.write_bytes(raw+b' ')
        broken(exe,record)
        for field in ('binding','table','front','trim'):
            bad = copy.deepcopy(original)
            if field=='binding':
                bad[field] ^= 1
            elif field=='front':
                data = bytearray(b64decode(bad[field]['payload']))
                data[0] ^= 1
                bad[field]['payload'] = b64encode(data).decode()
            else:
                bad[field]['card'] = 'A' if pair else 'B'
            canonical = encoded(bad)
            target.write_bytes(canonical if pair else canonical.replace(b'/',b'\\/'))
            broken(exe,record)
        target.write_bytes(raw)
        host(exe,record,stream(record,True))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--host',type=Path)
    p.add_argument('--fixture',action='store_true')
    p.add_argument('files',type=Path,nargs='+')
    args=p.parse_args()
    count=0
    for source in args.files:
        result=stream(source,args.fixture)
        host(args.host,source,result)
        cards=result['cards']
        assert len(cards)==(2 if source.suffix=='.pxduo' else 1)
        for row in cards:
            assert len(row['columns'])==4 and all(len(c['frames'])==7 for c in row['columns'])
            assert row['physicalChannelsVerified'] is False and row['voltageVerified'] is False
        if args.fixture:
            mutated(args.host,source)
        count+=len(cards)
    print('Stream FIFO checks:', len(args.files), 'files,', count,'fronts,', count*4,'columns,', count*672,'codes')


if __name__=='__main__':
    main()
