"""Recompute the front-end fields independently after a complete Swift file reopen."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_front_detail import read, summarize, compare, unique
from tools.verify_reference_time import virtual_bindings


def expected(path):
    origin = None
    if path.suffix.lower()=='.pxedge':
        source=read(path)
        assert source['format']=='SD200E01'
        pair=[source]
    else:
        with path.open('rb') as f:
            head=f.read(48)
            n=int.from_bytes(head[8:16],'little')
            joint=head[:6]==b'SD200J'
            size=131072 if joint else 65536
            assert 0<n<=size-48
            data=f.read(n)
            assert sha256(data).digest()==head[16:] and f.read(size-n-48)==bytes(size-n-48)
            source=json.loads(data,object_pairs_hook=unique)['source']
        if head[:8]==b'SD200T01':
            source=source['local']
        pair=[source['a'],source['b']] if joint else [source]
        # The Swift reader classifies virtual DMA bindings only after
        # checking all payloads. Preserve the independent source tags for
        # hardware files, unpaired identities and the older E01 files.
        if virtual_bindings(source, return_step=head[:8] == b'SD200T01'):
            origin = 'simulation'
    return dict(origin=origin or source['source'],cards=[summarize(x['table'],x['front']) for x in pair])


def run(host,files,native):
    def invoke(path):
        return subprocess.run([host,'--front-output' if native else 'front-detail',path],
                              capture_output=True,timeout=180)
    def reject(path):
        r=invoke(path)
        assert r.returncode>0 and not r.stdout, (path,r.returncode,r.stderr[-100:])
    n=0
    for path in files:
        want=expected(path)
        r=invoke(path)
        assert r.returncode==0,(path,r.returncode,r.stderr[-200:])
        actual=json.loads(r.stdout,object_pairs_hook=unique)
        compare(actual,want)
        assert len(want['cards']) in (1,2)
        if len(want['cards'])==2:
            assert [d['card'] for d in actual['cards']]==['A','B']
        n+=len(want['cards'])
        wrong_origin = 'directDMA' if want['origin']=='simulation' else 'simulation'
        for bad in (dict(actual,origin=wrong_origin),dict(actual,cards=actual['cards'][:-1])):
            try:
                compare(bad,want)
            except ValueError:
                pass
            else:
                raise AssertionError('recording scope lost')
        print(path.name,want['origin'],len(want['cards']),'card reports compared')
    with TemporaryDirectory() as folder:
        # A valid header alone cannot provide a result. Modify a payload
        # byte outside of the seven-frame metadata, then truncate the file.
        binary=next((f for f in files if f.suffix.lower()!='.pxedge'),None)
        if binary:
            other=Path(folder)/binary.name
            shutil.copyfile(binary,other)
            with other.open('r+b') as f:
                pos=f.seek(-9,2)
                byte=f.read(1)[0]
                f.seek(pos)
                f.write(bytes([byte^1]))
            reject(other)
            with other.open('r+b') as f:
                f.truncate(131072)
            reject(other)
        for suffix in ('.pxstream','.pxduo','.pxdepth','.csv','.json','.pxburst'):
            bad=Path(folder)/('unavailable'+suffix)
            bad.write_bytes(b'{}')
            reject(bad)
    print('Recorded front-end diagnostics:',n,'card reports, file integrity and unsupported formats checked')


if __name__=='__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('host',type=Path)
    parser.add_argument('files',type=Path,nargs='+')
    parser.add_argument('--native',action='store_true')
    opts=parser.parse_args()
    run(opts.host,opts.files,opts.native)
