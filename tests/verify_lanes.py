"""Compare the native untimed CSV exporter with independent paired/stream data."""
import argparse
import csv
from hashlib import sha256
import json
from pathlib import Path
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory

ROOT=Path(__file__).resolve().parents[1]
NAMES=['L0','L1','L2','L3']


def export(host,source,folder):
    def run():
        return subprocess.run([host,'lanes-export',source,folder],capture_output=True,timeout=90)
    result=run()
    assert result.returncode==0,result.stderr[-250:]
    info=json.loads(result.stdout)
    assert json.loads((folder/'index.json').read_bytes())==info and info['encoding']=='signed10'
    assert not any(info[k] for k in ('calibrated','timebaseVerified','physicalChannelsVerified'))
    assert run().returncode==1
    return info


def check_file(directory,part,expected,client):
    file=directory/part['file']
    assert sha256(file.read_bytes()).hexdigest()==part['csvSHA256']
    n=part['groups']
    origin=part['firstGroup']
    assert not part['internalPattern']
    if client:
        f=client.call('open',source='file',file=file.name)
        assert f['channels']==NAMES and f['unit']=='code' and not f['clockKnown']
        assert f['sourceFirst']==origin and f['count']==n
    with file.open() as stream:
        reader=csv.reader(stream)
        assert next(reader)==['sample']+[name+'_signed10' for name in NAMES]
        for i in range(n):
            row=list(map(int,next(reader)))
            assert row[0]==origin+i and len(row)==5 and row==next(expected)
            if client:
                if i%1024==0:
                    chunk=client.call('samples',frameId=f['frameId'],mode='raw',
                                      first=i,count=min(n-i,1024))['samples']
                assert row[1:]==[chunk[k][i%1024] for k in NAMES]
        assert next(reader,None) is None
    assert next(expected,None) is None
    return n*4


def check_pair(host,folder,desk):
    source=ROOT/'docs/v82-shared'
    index=export(host,source/'v82-session.json',folder)
    assert index['version']==82 and index['sourceKind']=='session' and len(index['parts'])==4
    assert index['sourceSHA256']==sha256((source/'v82-session.json').read_bytes()).hexdigest()
    with (source/'paired.csv').open() as file:
        reader=csv.reader(file)
        next(reader)
        paired=[list(map(int,row)) for row in reader]
    assert len(paired)==4096
    count=0
    client=desk('--root',str(folder)) if desk else None
    try:
        assert {p['label'] for p in index['parts']}=={'A1','B1','A2','B2'}
        for p in index['parts']:
            name,record=p['label']
            assert p['referenceGroup']==p['firstGroup']+1024
            i=int(name=='B')
            expected=([r[2+i]]+r[4+4*i:8+4*i] for r in paired if r[0]==int(record))
            count+=check_file(folder,p,expected,client)
    finally:
        if client:
            client.close()
    return count


def groups(file,start,count):
    with file.open('rb') as reader:
        for index in range(start,start+count):
            if index==start or index%3840==0:
                reader.seek(16384+(index//3840)*31312+320+(index%3840)*8)
            yield [index]+[v>>6 for v in struct.unpack('<4h',reader.read(8))]


def check_lags(host,source,folder,report):
    import math
    def audit(f):
        return subprocess.run([host,'lanes-audit',f],capture_output=True,timeout=90)
    output=audit(source)
    assert output.returncode==0,output.stderr[-250:]
    (row,)=json.loads(output.stdout)
    n=report['stats']['frames']*3840
    lags=[-2,-1,0,1,2]
    assert row['lags']==lags and row['groups']==n and row['pages']==(n+122879)//122880
    assert row['centerGroups']==n-4*row['pages'] and row['digest']==report['sha256']
    assert row['digestScope']=='frames' and row['card']==report['card']
    assert not any(row[k] for k in ('orderVerified','timebaseVerified','physicalChannelsVerified'))
    keys=[(i,j) for i in range(3) for j in range(i+1,4)]
    assert [(p['x'],p['y']) for p in row['pairs']]==keys
    # Independent signed-word decoder and page demeaning. Python integers
    # make the unnormalized sums exact even at the full page size.
    all_stats={key:[] for key in keys}
    for start in range(0,n,122880):
        length=min(122880,n-start)
        cols=list(zip(*(data[1:] for data in groups(source,start,length))))
        count=length-4
        for i,j in keys:
            a=cols[i][2:-2]
            sx=sum(a)
            xx=sum(x*x for x in a)-sx*sx/count
            entries=[]
            for lag in lags:
                b=cols[j][2+lag:length-2+lag]
                sy=sum(b)
                yy=sum(y*y for y in b)-sy*sy/count
                xy=sum(x*y for x,y in zip(a,b))-sx*sy/count
                entries.append((xx,yy,xy))
            all_stats[i,j].append(entries)
    def pearson(term):
        aa,bb,ab=term
        return ab/math.sqrt(aa*bb) if aa>0 and bb>0 else None
    def same(a,b):
        return (a==b or (None not in (a,b) and abs(a-b)<1e-9))
    for key,pair in zip(keys,row['pairs']):
        pages=all_stats[key]
        usable=adjacent=0
        for page in pages:
            values=list(map(pearson,page))
            if None not in values:
                usable+=1
                adjacent+=min(values[1:3])>max(abs(values[k]) for k in (0,3,4))
        assert (usable,adjacent)==(pair['usablePages'],pair['adjacentPages'])
        for i,lag in enumerate(zip(*pages)):
            rates=[v for v in map(pearson,lag) if v is not None]
            assert same(min(rates,default=None),pair['minimum'][i])
            assert same(max(rates,default=None),pair['maximum'][i])
            assert same(pearson(tuple(map(sum,zip(*lag)))),pair['rho'][i])
    bad=folder/'changed.pxstream'
    raw=bytearray(source.read_bytes())
    raw[-192]^=0x40
    bad.write_bytes(raw)
    assert audit(bad).returncode!=0
    sys.path.insert(0,str(ROOT/'tools'))
    from verify_stream_clock import compare
    clock=json.loads(subprocess.check_output([host,'stream-clock',source],timeout=60))
    compare(source,clock,report['stats']['frames'],report['sha256'],1250)
    assert clock['fit']['relativePPM']==clock['fit']['maxResidualGroups']==0
    assert subprocess.run([host,'stream-clock',bad],capture_output=True,timeout=60).returncode!=0
    assert audit(folder/'index.json').returncode!=0


def check_stream(host,source,folder,desk):
    index=export(host,source,folder)
    with source.open('rb') as stream:
        stream.seek(8)
        length=int.from_bytes(stream.read(8),'little')
        stream.seek(48)
        r=json.loads(stream.read(length))
    assert index.get('streamFront')==r.get('front')
    check_lags(host,source,folder,r)
    assert index['sourceSHA256']==r['sha256'] and index['sourceKind']==r['origin']
    count=0
    client=desk('--root',str(folder)) if desk else None
    try:
        for p in index['parts']:
            assert p['firstGroup']==count//4 and 'referenceGroup' not in p and p['label']==r['card']+'S'
            count+=check_file(folder,p,groups(source,count//4,p['groups']),client)
        assert count==r['stats']['frames']*3840*4
    finally:
        if client:
            client.close()
    return count


def main():
    args=argparse.ArgumentParser(description=__doc__)
    args.add_argument('host',type=Path)
    args.add_argument('stream',type=Path)
    args.add_argument('--desk',action='store_true',help='check every value via the existing local workbench')
    opts=args.parse_args()
    client=None
    if opts.desk:
        sys.path.insert(0,str(ROOT/'ScopeDesk/Tests'))
        from mcp_session import Client
        client=Client
    with TemporaryDirectory(dir=ROOT/'build/tests') as d:
        a=check_pair(opts.host,Path(d)/'pair',client)
        b=check_stream(opts.host,opts.stream,Path(d)/'stream',client)
        print(f'Lane export: paired {a} codes, stream {b} codes, untimed, no overwrite, ScopeDesk={opts.desk}')


if __name__=='__main__':
    main()
