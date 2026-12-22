"""Extract a verified open-slot window from the initial host report. Offline only."""
import argparse
import hashlib
import json
from pathlib import Path
if __package__:
    from .verify_session import require, check, check_live, live_properties, read_live
else:
    from verify_session import require, check, check_live, live_properties, read_live


def extract(root, version, name, acquisition=1):
    require(version>=51 and name in ('A','B'), 'unsupported version or board')
    prefix = f'v{version}-'

    def read(key):
        return json.loads((root / (prefix+key+'.json')).read_bytes())

    require(acquisition in (1,2),'invalid pass')
    step,tag=('stream','Live') if acquisition==1 else ('repeat','Repeat')
    phase=step+'-'+name.lower()
    a=read(phase)['cards']
    b=read('host-'+phase)['cards']
    prev=read(('stamp-b' if acquisition==1 else 'stream-b') if name=='A' else step+'-a')['cards']
    require(len(a)==len(b)==len(prev)==2,'missing card')
    event=read_live(root,version,name,acquisition)
    previous=read_live(root,version,name)['stablePosition'] if acquisition==2 else 0
    data=check_live(event,phase,name,a['AB'.index(name)]['registry_id'],version=version,acquisition=acquisition,previous=previous)
    for i,label in enumerate('AB'):
        p=a[i]['probe']
        check(a[i],label,port=2+i,via_8379=True,pci='1093:c4c4',subsystem='1093:76d0')
        check(b[i],label,registryID=int(a[i]['registry_id'],16),port=2+i,probe=p)
        check(p,label,PCICommand=0,ProbeVersion=version,StampReady=1,StampRestored=1)
        old=prev[i]['probe']
        require(a[i]['registry_id']==prev[i]['registry_id'],label+' registry mismatch')
        if acquisition==2:
            first=read_live(root,version,label)
            check(old,label,**live_properties(first))
            checked=check_live(first,phase,label,a[i]['registry_id'],version=version)
            require(checked==(root/(prefix+label+'-stream.raw')).read_bytes(),label+' original payload changed')
        if label==name:
            require(not any(k.startswith(tag) for k in old),label+' already sampled')
            require(dict(old,**live_properties(event))==p,label+' active status or unrelated change')
        else:
            require(old==p,label+' peer changed')
    return data


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--version',type=int,required=True)
    parser.add_argument('card',choices=('A','B'))
    parser.add_argument('--again',action='store_true')
    args=parser.parse_args()
    root=Path(__file__).resolve().parents[1]/'build'
    raw=extract(root,args.version,args.card,2 if args.again else 1)
    label="repeat" if args.again else "stream"
    output=root/f'v{args.version}-{args.card}-{label}.raw'
    with output.open('xb') as f:
        f.write(raw)
    print(json.dumps(dict(card=args.card,bytes=len(raw),sha256=hashlib.sha256(raw).hexdigest())))
