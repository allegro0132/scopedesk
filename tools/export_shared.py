"""Export paired raw columns relative to each board's own coarse trigger."""
import argparse
import csv
from hashlib import sha256
import json
from pathlib import Path
import struct

if __package__:
    from .verify_routed import verify_joint
    from .verify_session import require
    from .verify_shared import read_manifest
else:
    from verify_routed import verify_joint
    from verify_session import require
    from verify_shared import read_manifest


def rows(path, host=None):
    manifest=json.loads(path.read_bytes())
    version=manifest['probeVersion']
    ids=[manifest['cards'][c]['registryID'] for c in 'AB']
    require(path.name==f'v{version}-session.json' and version>=80,'unsupported capture name')
    trial=manifest['sharedReference']
    verify_joint(trial,ids,full_rate=version>=82)
    directory=path.parent
    require(manifest['source'] in ('directDMA','driverCache'),'unexpected source')
    m,summary=read_manifest(directory,version,ids,trial,manifest['source'])
    require(m==manifest,'capture changed')
    output=[['record','relative_group','A_group','B_group']+
            [f'{name}_word_{i}' for name in 'AB' for i in range(4)]]
    for record,suffix in ((1,'wave'),(2,'wave2')):
        first={}
        codes={}
        for name in 'AB':
            key=name+str(record)
            report=summary[key]
            start=report['startGroup']
            raw=(directory/f'v{version}-{name}-{suffix}.raw').read_bytes()
            require(sha256(raw).hexdigest()==report['sha256'],key+' file changed')
            offset=start*8-report['seek']
            codes[name]=[v>>6 for v in struct.unpack_from('<8192h',raw,offset)]
            first[name]=start
            if host:
                # A separate Swift export must match every word and index.
                with (host/f'{key}.csv').open() as source:
                    reader=csv.reader(source)
                    require(next(reader)==['card','record','word','code'],'unexpected CSV columns')
                    require(list(reader)==[[name,str(record),str(4*start+i),str(v)]
                                           for i,v in enumerate(codes[name])],key+' host CSV')
        for i in range(2048):
            output.append([record,i-1024,first['A']+i,first['B']+i]+
                          [x for name in 'AB' for x in codes[name][4*i:4*i+4]])
    return output


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('manifest',type=Path)
    parser.add_argument('csv',type=Path)
    parser.add_argument('--compare',type=Path,help='directory with Swift A1/A2/B1/B2 CSV exports')
    opt=parser.parse_args()
    data=rows(opt.manifest,opt.compare)
    with opt.csv.open('x',newline='',encoding='utf-8') as f:
        csv.writer(f,lineterminator='\n').writerows(data)
    print('Shared reference export: 4096 paired groups, 32768 signed codes, no interpolation')

