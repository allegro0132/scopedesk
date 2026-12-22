"""Compare Swift and independent front-end diagnostics, including rejected evidence."""
import argparse
from base64 import b64decode, b64encode
import copy
from hashlib import sha256
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_front_detail import compare, read, summarize, unique


def mutations(obj):
    if isinstance(obj,dict):
        for k,v in obj.items():
            yield {key:value for key,value in obj.items() if key != k}
            for bad in mutations(v):
                yield dict(obj,**{k:bad})
    elif isinstance(obj,list):
        yield obj[:-1]
        for i,v in enumerate(obj):
            for bad in mutations(v):
                yield obj[:i]+[bad]+obj[i+1:]
    elif isinstance(obj,bool):
        yield not obj
    elif type(obj) in (float,int):
        yield obj+1
    else:
        yield 'unexpected'


def damaged(table,front):
    for field, value in [('card','B' if front['card']=='A' else 'A'),('test','edge'),('passed',False),
                         ('tableSHA256','1'*64),('registryID','0x123'),('sha256','f'*64),
                         ('meta',front['meta'][:-1]),('payload','')]:
        yield table,dict(front,**{field:value})
    for i in range(16):
        r=copy.deepcopy(front)
        r['meta'][i]^=1 if i not in (6,7,8) else 1<<31
        yield table,r
    for i in range(4):
        data=bytearray(b64decode(front['payload']))
        j=i*4+96*i*4
        raw=int.from_bytes(data[j:j+4],'little')
        data[j:j+4]=((raw & ~1023) | (511+i%2)).to_bytes(4,'little')
        yield table,dict(front,payload=b64encode(data).decode(),sha256=sha256(data).hexdigest())
    for field,value in [('card','B' if table['card']=='A' else 'A'),('version',table['version']+1),
                        ('count',28671),('pageRestored',False),('pciRestored',False),('matched',62),
                        ('numeric',''),('sha256','a'*64)]:
        yield dict(table,**{field:value}),front


def check(exe,folder,host=False,full=False):
    v=folder.name.split('-v')[-1]
    def invoke(a,b):
        return subprocess.run([exe,'front-detail' if host else '--front-detail',a,b],
                              capture_output=True,timeout=12)
    tested=0
    for name in 'AB':
        t,f=[folder/f'v{v}-{name}-{item}.json' for item in ('calibration','front')]
        if not (t.is_file() and f.is_file()):
            continue
        table,front=read(t),read(f)
        assert table['card']==name and str(table['version'])==v
        expected=summarize(table,front)
        out=invoke(t,f)
        assert out.returncode==0, (f,out.stderr[-200:])
        actual=json.loads(out.stdout,object_pairs_hook=unique)
        compare(actual,expected)
        altered=0
        for mod in mutations(actual):
            try:
                compare(mod,expected)
            except ValueError:
                altered+=1
            else:
                raise AssertionError('altered report accepted')
        refused=0
        if full:
            with TemporaryDirectory() as d:
                a,b=Path(d)/'a.json',Path(d)/'b.json'
                for ct,cf in damaged(table,front):
                    try:
                        summarize(ct,cf)
                    except (ValueError,TypeError,IndexError):
                        pass
                    else:
                        raise AssertionError(('invalid source',refused))
                    a.write_text(json.dumps(ct))
                    b.write_text(json.dumps(cf))
                    r=invoke(a,b)
                    assert r.returncode>0 and not r.stdout,(f,refused,r.returncode,r.stderr[-80:])
                    refused+=1
                for content in (b'',b'[1,]',b' '*1048577):
                    a.write_bytes(content)
                    r=invoke(a,f)
                    assert r.returncode>0 and not r.stdout
                    refused+=1
        assert altered>350
        print('v'+v,name,'28 frames by column',altered,'report changes,',refused,'invalid inputs rejected')
        tested+=1
    return tested


if __name__=='__main__':
    p=argparse.ArgumentParser()
    p.add_argument('exe',type=Path)
    p.add_argument('folder',type=Path,nargs='+')
    p.add_argument('--host',action='store_true')
    p.add_argument('--full',action='store_true')
    args=p.parse_args()
    n=sum(check(args.exe,d,args.host,args.full) for d in args.folder)
    assert n>0
    print('Front-end detail:',n,'saved card reports,',n*672,'signed FIFO values')
