"""Compare Swift playback and CSV against the independent probe reader."""
from array import array
from csv import DictReader
from hashlib import sha256
import json
from pathlib import Path
import subprocess
import sys
import tempfile

sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'tools'))
import probe_response as ref


def run(exe,*args,data=None):
    return json.loads(subprocess.run([exe,*args],input=data,check=True,stdout=subprocess.PIPE).stdout)


def patterns(exe,tmp):
    count=0
    errors=set()
    for ns in (16,20,24,32,40,64,80,100,400,600,1000,2000,4000,5000,10000):
        for mode,cycles in (('clean',41),('short',6),('defects',45),('edges',42)):
            size=cycles*1_000_000//ns+1
            words=array('h')
            for i in range(size):
                t=ns*i+128400
                x=-110 if t%1_000_000<500000 else 110
                noise=(i*47)%7-3
                if mode in ('clean','short'):
                    codes=(x+noise,-x,x//10,9)
                    want=[0,1,2] if mode=='clean' else []
                elif mode=='defects':
                    codes=(x if i<3*size//4 else -110,
                           -512 if x<0 else 511,
                           110 if t%900000<450000 else -110,
                           -110 if t%1000000<400000 else 110)
                    want=[]
                else:
                    codes=(x+noise*13,8 if x>0 else -8,7 if x>0 else -8,
                           (-512 if x<0 else 511) if i%500==499 else x)
                    want=[1,3]
                words.extend(x*64 for x in codes)
            if sys.byteorder!='little':
                words.byteswap()
            b=words.tobytes()
            path=tmp/'report.csv'
            result=run(exe,str(ns),path,data=b)
            period=ns/1000 if ns%1000 else ns//1000
            expected=ref.analyze((b[i:i+8192] for i in range(0,len(b),8192)),period,size,sha256(b).hexdigest())
            assert result==expected,(ns,mode,result,expected)
            assert result['candidateLanes']==want,(ns,mode,result)
            with path.open() as f:
                csv=list(DictReader(f))
            assert len(csv)==4
            for old,new in zip(expected['lanes'],csv):
                assert new['retained_sha256']==result['retainedSHA256'] and new['card']=='A'
                assert int(new['lane'])==old['lane'] and int(new['nominal_group_ns'])==ns
                assert new['matching_1kHz']==str(old['candidate']).lower()
                assert new['reasons']=='|'.join(old['reasons']) and new['synchronized']=='false'
                assert new['calibrated']==new['source_verified']==new['physical_channels_verified']==new['timebase_verified']=='false'
                assert int(new['rail_samples'])==old['railSamples']
                errors.update(old['reasons'])
            count+=1
    assert len(errors)==7
    return count


if __name__=='__main__':
    exe,ring,pair=map(Path,sys.argv[1:])
    duo=pair/'brief/AB.pxduo'
    single=ring/'quick/A.pxstream'
    check=run(exe,single,duo)
    assert check==ref.evaluate(single,True)['cards']['A']
    files=[single,ring/'held-5/A.pxstream',ring/'rate750-3/A.pxstream',duo,pair/'time10/AB.pxduo']
    for path in files:
        assert run(exe,path)==ref.evaluate(path,True),path
    with tempfile.TemporaryDirectory() as d:
        total=patterns(exe,Path(d))
    print(f'Square response: {total} patterns, all seven rejection reasons, {len(files)} archives, Swift, CSV and Python agree')
