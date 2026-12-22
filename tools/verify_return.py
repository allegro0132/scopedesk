"""Independently recompute a local return step. Does not probe hardware."""
from array import array
import argparse
from hashlib import sha256
import json
from pathlib import Path
import sys

if __package__:
    from .verify_manual import read_file, verify_binding, HEADER, PAGE, PRE, require
    from .verify_levels import GROUPS, audit_parts, same
else:
    from verify_manual import read_file, verify_binding, HEADER, PAGE, PRE, require
    from verify_levels import GROUPS, audit_parts, same


def analyze(data,step):
    raw=array('h')
    raw.frombytes(data)
    if sys.byteorder!='little':
        raw.byteswap()
    require(len(raw)==4*GROUPS,'group count')
    results=[]
    for i in range(4):
        col=raw[i::4]
        pre,tail=sum(col[PRE-8192:PRE])/(8192*64),sum(col[-8192:])/(8192*64)
        post=col[PRE:]
        s=dict(beforeCodes=pre,afterCodes=tail,minimum=min(post)//64,maximum=max(post)//64,
               rails=post.count(-32768)+post.count(32704))
        if i//2==step['input']:
            rising=step['input']==1
            high,low=step['highCode']*64,step['lowCode']*64
            half=(pre+.5*step['expectedDeltaCodes'])*16*64
            for n in range(0,len(post)-15,16):
                avg=sum(post[n:n+16])
                if avg<=half if rising else avg>=half:
                    s['firstHalfBlock']=n
                    break
            armed=False
            s['crossings']=0
            for n,code in enumerate(post):
                if armed:
                    if code>=high if rising else code<=low:
                        s['crossings']+=1
                        s.setdefault('firstCrossing',n)
                        armed=False
                elif code<=low if rising else code>=high:
                    armed=True
        results.append(s)
    return results


def inspect(path,report=None,csv=None,*,model=False):
    require(path.suffix==('.fixture' if model else '.pxreturn') and path.is_file()
            and not path.is_symlink() and path.stat().st_size==HEADER+106*PAGE,'return file required')
    context,retained={},[]
    with path.open('rb') as f:
        result=read_file(f,context=context,retain=retained,step=True)
    change=result['receipt']['change']
    expected=dict(tableSHA256=context['tableHash'],change=change,
                  slots=[analyze(raw,change) for raw in retained])
    if report:
        require(report.is_file() and not report.is_symlink() and report.stat().st_size<100000
                and same(json.loads(report.read_bytes()),expected),'return response changed')
    if csv:
        columns=dict(card=context['name'],version=context['version'],
                     slots=[dict(record=k+1,firstGroup=x,referenceGroup=x+PRE) for k,x in enumerate(context['first'])])
        actual,parts=audit_parts(csv,columns,retained)
        want=dict(version=context['version'],source=path.name,sourceKind='biasReturn',
                  sourceSHA256=sha256(path.read_bytes()).hexdigest(),encoding='signed10',
                  calibrated=False,timebaseVerified=False,physicalChannelsVerified=False,
                  parts=parts,returnResponse=expected)
        require(same(actual,want),'return export or provenance changed')
    return expected


if __name__=='__main__':
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('path',type=Path)
    ap.add_argument('--response',type=Path)
    ap.add_argument('--csv',type=Path)
    ap.add_argument('--version',type=int)
    ap.add_argument('--through',choices=('return-a','return-b','live'),default='live')
    ap.add_argument('--collect',action='store_true')
    args=ap.parse_args()
    if args.version:
        require(not args.csv and not args.response,'use single-file verification for CSV')
        out=verify_binding(args.path,args.version,args.through,collect=args.collect,step=True)
    else:
        require(args.through=='live' and not args.collect,'use a session for collection')
        out=inspect(args.path,args.response,args.csv)
    print(json.dumps(out,sort_keys=True,indent=2,allow_nan=False))
