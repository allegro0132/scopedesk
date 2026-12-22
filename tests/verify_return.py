"""Compare the two local return fixtures, without treating them as actual captures."""
from copy import deepcopy
from io import BytesIO
from pathlib import Path
import struct
import sys
from tempfile import TemporaryDirectory
from uuid import uuid4
from verify_input import alter, header
from tools.verify_manual import HEADER, PAGE, read_file, collect_capture
from tools.verify_full_analog import canonical
from tools.verify_return import inspect


def main(folder):
    rejected=0
    def reject(fn):
        nonlocal rejected
        try:
            fn()
        except (TypeError,ValueError,KeyError,IndexError,struct.error,OverflowError):
            rejected+=1
        else:
            raise AssertionError('return evidence accepted')
    for slot,card in enumerate('AB'):
        file=folder/f'return-{card}.fixture'
        response=inspect(file,file.with_suffix('.fixture.json'),model=True)
        raw=file.read_bytes()
        proof=read_file(BytesIO(raw),step=True)
        report=proof['receipt']
        assert response['change']==report['change'] and report['card']==card
        assert report['fields']['InputKey']==(slot+1)*65536+2000
        assert 32000<=report['elapsedUS']<50000 and proof['summary']['anchors']==2
        assert not proof['calibrated'] and not proof['physicalChannelsVerified']
        assert not proof['timebaseVerified'] and not proof['summary']['deltas']
        assert response['slots'][0][slot*2+1]['crossings']==0
        assert response['slots'][1][slot*2+1]['firstCrossing']==900
        assert 'crossings' not in response['slots'][1][2-2*slot]
        assert len(raw)==HEADER+106*PAGE
        doc=header(raw)
        src=doc['source']['local']

        class Archive:
            version=src['table']['version']
            def log(self,key):
                assert key=='prepared'
                return {'bindings':dict(A=0x111,B=0x112)}
            def read(self,key):
                return {card+'-calibration':src['table'],card+'-adc-trim':src['trim'],card+'-front':src['front']}[key]
        session=Archive(),card,report
        assert read_file(BytesIO(raw),step=True,session=session)==proof
        reject(lambda:read_file(BytesIO(raw)))
        reject(lambda:read_file(BytesIO(alter(dict(source=src,summary=doc['summary']),b'SD200M01')+raw[HEADER:])))
        with TemporaryDirectory(dir=folder) as root:
            root=Path(root)
            token=str(uuid4()).upper()
            session_dir=root/token
            session_dir.mkdir()
            (session_dir/(card+'.pxreturn')).write_bytes(raw)
            for k,part in [('return',report),('front',src['front']),('adc-trim',src['trim']),
                           ('calibration',src['table'])]:
                (session_dir/f'{card}-{k}.json').write_bytes(canonical(part))
            copy=root/'accepted.pxreturn'
            collect_capture(root,copy,token,session,proof['summary'],step=True)
            assert copy.read_bytes()==raw and copy.stat().st_mode&0o777==0o600
            for j in [0,1,12,105]:
                damaged=bytearray(raw)
                damaged[HEADER+PAGE*j+331]^=8
                reject(lambda:read_file(BytesIO(damaged),step=True))
        def change(doc):
            data=alter(doc,b'SD200T01')
            class Prefix:
                first=True
                def read(self,n):
                    assert self.first and n==HEADER,'corrupt prefix reached DMA pages'
                    self.first=False
                    return data
            reject(lambda:read_file(Prefix(),step=True,session=session))
        for index in range(64):
            invalid=deepcopy(doc)
            invalid['source']['local']['receipt'][index]=(1<<64)-1
            change(invalid)
        for index,delta in [(2,1),(2,1<<32),(2,1<<48),(3,1<<32),(4,1),(4,1<<32),
                            (5,1<<32),(9,1<<32),(9,8192<<40),(10,1<<32)]:
            invalid=deepcopy(doc)
            invalid['source']['local']['receipt'][index]^=delta
            change(invalid)
        for index,value in [('bindings',['0x112','0x111']),('source','fixture'),('trim',{}),('choice',1)]:
            invalid=deepcopy(doc)
            invalid['source']['local'][index]=value
            change(invalid)
        for k in report['change']:
            wrong=deepcopy(report)
            wrong['change'][k]+=1
            reject(lambda:read_file(BytesIO(raw),step=True,session=(Archive(),card,wrong)))
    print('Local step: four slots, two independent code comparisons and',rejected,'rejections')


if __name__=='__main__':
    main(Path(sys.argv[1]))
