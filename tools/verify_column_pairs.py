"""Match the read-only column lag reports to the v86/v87 archive digests."""
from pathlib import Path
import argparse
import json
import math
import subprocess

ROOT=Path(__file__).resolve().parents[1]
PAIRS=[(a,b) for a in range(3) for b in range(a+1,4)]


def check(ok,tag):
    if not ok:
        raise ValueError(f'invalid lane evidence for {tag}')


def sources():
    for version in (86,87):
        doc=json.loads((ROOT/'docs'/f'v{version}-session.json').read_bytes())
        for card,record in doc.get('depth',{}).items():
            yield (version,f'v{version}-depth/{card}.pxdepth',record,'retained',1,22)
        for card,record in doc.get('stream',doc)['cards'].items():
            name=f'v{version}-ring{card[1:]}/{card[0]}.pxstream'
            yield (version,name,record,'frames',record['divisor'],(record['frames']+31)//32)


def report(load):
    rows={}
    for version,name,stored,scope,divisor,pages in sources():
        row=load(name)
        label=Path(name).stem
        channel=label[0]
        record=int(label[1:]) if len(label)>1 else 1
        key='retainedSHA256' if scope=='retained' else 'frameSHA256'
        expected=dict(version=version,source=Path(name).name,origin='directDMA',card=channel,record=record,
                      digestScope=scope,digest=stored[key],divisor=divisor,pages=pages,groups=stored['groups'],
                      centerGroups=stored['groups']-4*pages,lags=[-2,-1,0,1,2],orderVerified=False,
                      timebaseVerified=False,physicalChannelsVerified=False)
        check({k:v for k,v in row.items() if k!='pairs'}==expected,name)
        check([(p['x'],p['y']) for p in row['pairs']]==PAIRS,name)
        for p in row['pairs']:
            check(0<=p['adjacentPages']<=p['usablePages']==pages,name)
            for k in ('minimum','rho','maximum'):
                check(len(p[k])==5 and all(math.isfinite(x) and abs(x)<=1 for x in p[k]),name)
            check(all(a<=b for a,b in zip(p['minimum'],p['maximum'])),name)
        rows[name]=row
    summary={}
    # These are the actual v86/v87 recordings. New selectors do not add
    # evidence to this historical set.
    for div in (1,1250,2500,5000,12500):
        selected=[v for v in rows.values() if v['divisor']==div]
        check(len(selected)==(4 if div==1 else 2),div)
        pairs=[p for row in selected for p in row['pairs'] if (p['x'],p['y']) in ((0,1),(2,3))]
        near=[v for p in pairs for v in p['rho'][1:3]]
        far=[abs(p['rho'][i]) for p in pairs for i in (0,3,4)]
        controls=[abs(v) for row in selected for p in row['pairs']
                  if p['x']<2 and p['y']>=2 for v in p['rho']]
        n=sum(p['usablePages'] for p in pairs)
        both=sum(p['adjacentPages'] for p in pairs)
        if div==1:
            check(n==both==176 and min(near)>max(max(far),max(controls)),div)
        else:
            check(n>both and max(map(abs,near))<0.01,div)
        summary[str(div)]=dict(records=len(selected),groups=sum(row['groups'] for row in selected),
            adjacentPages=both,pairPages=n,minNear=min(near),maxNear=max(near),
            maxAbsOtherLag=max(far),maxAbsCrossPair=max(controls))
    return dict(summary=summary,records=rows)


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    mode=parser.add_mutually_exclusive_group()
    mode.add_argument('--host',type=Path,help='recompute from local archives with PXIeHost lanes-audit')
    mode.add_argument('--reports',type=Path,help='assemble separately generated lanes-audit files')
    parser.add_argument('--root',type=Path,default=ROOT/'build')
    args=parser.parse_args()
    if args.host:
        def load(name):
            data=subprocess.check_output([args.host,'lanes-audit',args.root/name],timeout=300)
            (row,)=json.loads(data)
            return row
    elif args.reports:
        def load(name):
            (row,)=json.loads((args.reports/(name.replace('/','-')+'.json')).read_bytes())
            return row
    else:
        saved=json.loads((ROOT/'docs'/'column-pairs.json').read_bytes())
        check(saved==report(saved['records'].__getitem__),'summary')
        print('Four full-rate slots and eight stream files agree with v86/v87 digests and saved summaries.')
        return
    print(json.dumps(report(load),sort_keys=True,indent=2,allow_nan=False))


if __name__=='__main__':
    main()

