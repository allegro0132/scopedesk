"""Cross-check private synthetic records from ManualTest, never an installed driver."""
from copy import deepcopy
from io import BytesIO
from pathlib import Path
import struct
import sys
from tempfile import TemporaryDirectory
from uuid import uuid4

from verify_input import alter, corruptions, header
from tools.verify_manual import HEADER, PAGE, read_file, collect_capture, offset_steps
from tools.verify_full_analog import canonical
from tools.verify_input import read_file as analog


def main(path):
    if not __debug__:
        raise SystemExit('assertions required')
    count=0

    def reject(check):
        nonlocal count
        try:
            check()
        except (KeyError,TypeError,ValueError,IndexError,struct.error,OverflowError):
            count+=1
        else:
            raise AssertionError(f'accepted local-reference alteration {count}')

    for a in range(-4,5):
        for b in range(-4,5):
            tag=128+9*(a+4)+b+4 if (a,b)!=(0,0) else 0
            assert offset_steps((tag<<16)+1000,123)==(a,b)
            if tag:
                reject(lambda:offset_steps((tag<<16)+1000,122))
    for tag in (1,2,127,168,209,65535,65536):
        reject(lambda:offset_steps((tag<<16)+1000,123))
    small='--small' in sys.argv
    minimum='--50mv' in sys.argv
    again='--again' in sys.argv
    wide='--wide' in sys.argv
    coupled='--coupling' in sys.argv
    mixed='--mixed' in sys.argv
    load=mixed or '--load' in sys.argv
    cases=[(50,20),(5000,300)] if load else [(10000,20)]*4 if again else [(20000,20),(50000,300)] if wide else [(50,20),(200,300)] if minimum else [(100,20),(500,300)] if small else [(1000,20),(10000,300)]
    previous=0
    first=None
    for number,(span,band) in enumerate(cases,1):
        file=f'round-{number}.fixture' if again else f'local-{span}.fixture'
        raw=(path/file).read_bytes()
        assert len(raw)==HEADER+106*PAGE
        doc=header(raw)
        held=[]
        proof=read_file(BytesIO(raw),retain=held)
        report=proof['receipt']
        assert report['rangeMV']==span and report['bandMHz']==band
        target=((-4,3) if band==20 else (2,-1)) if coupled or wide or minimum or small or '--positions' in sys.argv else (0,0)
        if load:
            target=(-4,3) if number==1 else ((0,-3) if mixed else (0,0))
            if mixed:
                assert report['fields']['InputKey']&65535>=0xd000
                for bit in range(16):
                    item=deepcopy(doc)
                    item['source']['receipt'][2]^=1<<bit
                    reject(lambda:read_file(BytesIO(alter(item,b'SD200M01')+raw[HEADER:])))
        if again:
            target=((0,0),(-3,0),(0,3),(0,0))[number-1]
            assert proof['round']==number and proof['previousReference']==previous
            assert report['fields']['ManualReceiver']==0x3c076
            if number==1:
                first=raw[HEADER:HEADER+PAGE]
            else:
                reject(lambda:read_file(BytesIO(raw[:HEADER]+first+raw[HEADER+PAGE:])))
                for i in (13,14,15):
                    page=bytearray(raw)
                    page[HEADER+8*i]^=1
                    reject(lambda:read_file(BytesIO(page)))
                del page
                for i,value in [(56,0),(56,1<<61),(56,proof['referenceTicks'][0]),(57,2),
                                 (57,0x10003c076),(58,1),(60,80),(60,16)]:
                    x=deepcopy(doc)
                    x['source']['receipt'][i]=value
                    reject(lambda:read_file(BytesIO(alter(x,b'SD200M01')+raw[HEADER:])))
            previous=proof['referenceTicks'][-1]
        assert offset_steps(report['fields']['InputKey'],doc['source']['table']['version'])==target
        assert report['fields']['InputKey']>>24==((5,14)[number-1] if load else number if coupled else 0)
        if load:
            reject(lambda:offset_steps(report['fields']['InputKey'],139))
            for field,flip in ((2,1<<26),(2,1<<27),(2,1<<28),(3,1),(4,1<<32),(5,1<<63)):
                broken=deepcopy(doc)
                broken['source']['receipt'][field]^=flip
                reject(lambda:read_file(BytesIO(alter(broken,b'SD200M01')+raw[HEADER:])))
        if coupled or load:
            reject(lambda:offset_steps(report['fields']['InputKey'],137))
            for field,flip in ((2,1<<24),(2,1<<25),(5,1<<48),(5,1<<60)):
                broken=deepcopy(doc)
                broken['source']['receipt'][field]^=flip
                reject(lambda:read_file(BytesIO(alter(broken,b'SD200M01')+raw[HEADER:])))
        assert report['fields']['ManualSource']==1 and report['fields']['InputEventBytes']==64
        assert len(held)==2 and len(set(held))==2 and len(held[0])==2639936*8
        assert proof['summary']['seams']==1374 and proof['summary']['anchors']==2
        assert proof['summary']['deltas']==[] and 'triggerChoice' not in proof['summary']
        assert not any(proof[x] for x in ('calibrated','physicalChannelsVerified','timebaseVerified'))
        src=doc['source']

        class Archive:
            version=src['table']['version']
            def log(self,k):
                assert k=='prepared'
                return {'bindings':dict(A=0x111,B=0x112)}
            def read(self,k):
                return {'A-calibration':src['table'],'A-adc-trim':src['trim'],'A-front':src['front']}[k]

        session=(Archive(),'A',report)
        assert read_file(BytesIO(raw),session=session)==proof
        with TemporaryDirectory(dir=path) as tmp:
            root=Path(tmp).resolve(strict=True)
            token=str(uuid4()).upper()
            folder=root/token
            folder.mkdir(mode=0o700)
            session_file=folder/'A.pxmanual'
            session_file.write_bytes(raw)
            copy=root/'copy.pxmanual'
            for field,value in [('manual',report),('front',src['front']),('adc-trim',src['trim']),
                                ('calibration',src['table'])]:
                (folder/('A-'+field+'.json')).write_bytes(canonical(value))
            def collect():
                collect_capture(root,copy,token,session,proof['summary'])
            alias=folder.with_name(str(uuid4()).upper())
            alias.symlink_to(folder)
            reject(lambda:collect_capture(root,copy,alias.name,session,proof['summary']))
            reject(lambda:collect_capture(root,copy,token,session,{}))
            assert not copy.exists() and not copy.is_symlink()
            collect()
            reject(collect)
            assert copy.read_bytes()==raw and copy.stat().st_mode&0o777==0o600
        reject(lambda:read_file(BytesIO(raw),session=(Archive(),'B',report)))
        reject(lambda:analog(BytesIO(raw)))
        reject(lambda:analog(BytesIO(raw),fixture=True))
        corruptions(raw,doc,b'SD200M01',read_file,reject)
        if load:
            w=doc['source']['receipt']
            load_mask=(w[2]>>26)&3
            assert load_mask and (w[63]&0xffffffff)==w[6]>>32==(0xc03^load_mask) and w[9]>>40==0xc03
            for i,base in ((6,32),(9,40),(63,0)):
                for diff in (1,2,3,0x100,0x400,0x800,0x800000):
                    x=deepcopy(doc)
                    x['source']['receipt'][i]^=diff<<base
                    reject(lambda:read_file(BytesIO(alter(x,b'SD200M01')+raw[HEADER:]),session=session))
        for change in ('binding','reversed','old','edge','selector','quiet','stop','marker','rounded','legacy','stale','partial'):
            x=deepcopy(doc)
            s=x['source']
            v=s['receipt']
            if change=='binding': s['bindings'][1]='0x113'
            if change=='reversed': s['bindings'].reverse()
            if change=='old': s['table']['version']=115
            if change=='edge': s['choice']=1
            if change=='selector': v[8]=0x10130<<32|3
            if change=='quiet': v[15]=v[14]
            if change=='stop': v[10]^=1<<32
            if change=='marker': v[0]^=(0x107^0x103)<<32
            if change=='legacy': v[9]^=0x20<<32
            if change=='stale': v[8]=(0x3c076<<32)|(v[8]&0xffffffff)
            if change=='partial': v[9]^=0x30<<32
            if change=='rounded': v[2]^=1<<32
            reject(lambda:read_file(BytesIO(alter(x,b'SD200M01')+raw[HEADER:]),session=session))
        del raw,held
    print(f'Local references, {2*len(cases)} full slots and {count} rejected changes')


if __name__=='__main__':
    main(Path(sys.argv[1]))
