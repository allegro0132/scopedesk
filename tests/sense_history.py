"""Run only the simulated quiet receiver using previously saved front-end checks."""
from base64 import b64decode
from hashlib import sha256
import argparse
import json
from pathlib import Path
import struct
import subprocess
import sys
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_analog import validate_report
from tools.verify_sense import settings, validate, require


def verify(root,exe,version):
    folder=root/f'verified-v{version}'
    seen=set()
    results=[]
    for name in 'AB':
        def read(suffix):
            return json.loads((folder/f'v{version}-{name}-{suffix}.json').read_bytes())
        table,front=read('calibration'),read('front')
        rid=table['registryID']
        require(rid not in seen,'duplicate device')
        seen.add(rid)
        data=validate(table,name,rid,version)
        summary,_=validate_report(front,'front-'+name.lower(),data,rid,version)
        mv=summary['rangeMV']
        inp=struct.pack('<16Q',*front['meta'])+data+b64decode(front['payload'],validate=True)
        result=subprocess.run([exe,'--history'],input=inp,stdout=subprocess.PIPE,check=True,timeout=20).stdout
        require(len(result)==32*128,'synthetic responses')
        digest=sha256()
        for key,meta in enumerate(struct.iter_unpack('<16Q',result),1):
            p,_,n,delay=settings(data,mv,key)
            words=p['offsetDAC']+[p['lowDAC'],p['highDAC']]
            packed=sum(v<<(16*i) for i,v in enumerate(words))
            require(meta[1]==int(rid,16) and meta[2]==(mv<<32)+key and meta[3]==packed and
                    meta[4]==(delay<<32)+2*n+8 and meta[5]&0xffffffff==0x7d7f and
                    meta[7]&0xffffffff==n and meta[13]>>32>=10000,'quiet trace mismatch')
            digest.update(struct.pack('<4Q',meta[2],meta[3],meta[4],meta[5]&0xffffffff))
        results.append(dict(sourceVersion=version,card=name,rangeMV=mv,syntheticSettings=32,
                            settingsSHA256=digest.hexdigest()))
    return results


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('exe',type=Path)
    p.add_argument('--root',type=Path,default=Path('build'))
    p.add_argument('--versions',type=int,nargs='+',default=[100,102,105,108])
    a=p.parse_args()
    rows=[r for v in a.versions for r in verify(a.root,a.exe,v)]
    print(json.dumps(dict(origin='virtual',frontChecks=rows),indent=2,sort_keys=True))
