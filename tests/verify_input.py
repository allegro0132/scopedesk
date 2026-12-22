"""Review private synthetic traces from tests/InputTest.swift."""
from copy import deepcopy
from hashlib import sha256
from io import BytesIO
import json
from pathlib import Path
import struct
import sys

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_input import HEADER, PAGE, canonical, decode, identical, read_file, validate


def header(raw):
    n=struct.unpack_from('<Q',raw,8)[0]
    return json.loads(raw[48:48+n])


def alter(obj,magic=b'SD200I01'):
    data=canonical(obj)
    assert 0<len(data)<=HEADER-48
    return magic+struct.pack('<Q',len(data))+sha256(data).digest()+data+bytes(HEADER-48-len(data))


def corruptions(raw,initial,magic,read_file,reject):
    for i in range(64):
        obj=deepcopy(initial)
        obj['source']['receipt'][i]=2**64-1
        damaged=alter(obj,magic)
        # A truncated body is not evidence that the header was rejected.
        class StopAfterHeader:
            sent=False
            def read(self,n):
                assert n==HEADER and not self.sent
                self.sent=True
                return damaged
        reject(lambda:read_file(StopAfterHeader()))
    for name in ('card','identity','hash','bindings','range','adc','empty','source'):
        obj=deepcopy(initial)
        src=obj['source']
        if name=='card': src['table']['card']='B'
        if name=='identity': src['table']['registryID']='0xabc'
        if name=='hash': src['table']['sha256']='0'*64
        if name=='bindings': src['bindings']*=2
        if name=='range': src['front']['meta'][5]^=1<<49
        if name=='adc': src['trim']['meta'][8]^=1<<32
        if name=='empty': src['receipt']=[]
        if name=='source': src['source']='fixture'
        damaged=alter(obj,magic)
        reject(lambda:read_file(StopAfterHeader()))
    for pos in (0,16,HEADER-1,HEADER,HEADER+16,HEADER+128+8,
                HEADER+PAGE+128+320,HEADER+53*PAGE+8,len(raw)-1):
        def test():
            f=BytesIO(raw)
            f.seek(pos)
            f.write(bytes([raw[pos]^1]))
            f.seek(0)
            read_file(f)
        reject(test)
    reject(lambda:read_file(BytesIO(raw[:-PAGE])))
    reject(lambda:read_file(BytesIO(raw+b'x')))


GRID=list(range(1,33))+[256+8*(n-20)+tag for n in range(21,50) if n%10 for tag in range(8)]
assert len(set(GRID))==248
SPANS=(50,100,200,500,1000,2000,5000,10000,20000,50000)
CANDIDATES=[(mv,k) for mv in SPANS for k in GRID if (20+10*((k-1)//8) if k<=32 else 20+(k-256)//8)*mv%200==0]
assert len(CANDIDATES)==2056
NEAR=[512,513,514,515]+list(range(520,672))
CANDIDATES=[(mv,k) for mv in SPANS for k in GRID+NEAR
            if ((k-512)//8 if k>=512 else 20+10*((k-1)//8) if k<=32 else 20+(k-256)//8)*mv%200==0]
assert len(CANDIDATES)==3336 and len(set(CANDIDATES))==3336


def main(path):
    if not __debug__:
        raise SystemExit('assertions required')
    failures=0

    def reject(check):
        nonlocal failures
        try:
            check()
        except (KeyError,TypeError,ValueError,IndexError,struct.error,OverflowError):
            failures+=1
        else:
            raise AssertionError(f'accepted alteration {failures}')

    reports=json.loads((path/'input-expired.json').read_bytes())
    assert len(reports)==24540
    paths=[(mv,k|(tag<<24)) for mv,k in CANDIDATES for tag in (0,*range(4,16),1,2,3)
           if (not tag or (tag<4 and k in (1,32,352,495,512,515,520,671))
               or (tag>=4 and mv<=5000 and k in (1,32,512,671)))]
    initial=paths
    paths=[]
    for mv in SPANS:
        paths.extend(row for row in initial if mv==row[0])
        for step in (-4,-1,1,4):
            for load in (0,3):
                if load and mv>=5000:
                    continue
                high=((168+8*step)<<16)|((1 if step<0 else 2)<<24)|(load<<26)
                paths.extend((mv,high|key) for key in range(512,516))
    assert len(paths)*6==len(reports)
    with (path/'model-9.fixture').open('rb') as f:
        cal=header(f.read(HEADER))['source']['table']
    version=cal['version']
    data=validate(cal,'A','0x1c8',version)
    for i,r in enumerate(reports):
        span,key=paths[i//2%len(paths)]
        band=(20,175,300)[i//(len(paths)*2)]

        def check(w):
            return decode(w,data,'A','0x1c8',version,span,0,band=band)
        result=check(r['words'])
        if key>>26:
            w=r['words']
            active=0xc03^(key>>26)
            assert w[5]>>48==0xc03 and ((w[5]>>32)&65535)==active==(w[12]&0xffffffff)
            for j,bit in ((5,32),(5,48),(12,0)):
                damaged=w.copy()
                damaged[j]^=(key>>26)<<bit
                reject(lambda:check(damaged))
        for bad_band in (20,175,300,500):
            if bad_band!=band:
                reject(lambda:decode(r['words'],data,'A','0x1c8',version,span,0,band=bad_band))
        assert identical(result,r) and r['records']==i%2 and r['key']==key
        assert not r['fields']['InputMaster'] and not r['fields']['InputTransfers']
        for k in range(16):
            bad=r['words'].copy()
            bad[k]=2**64-1
            reject(lambda:check(bad))
        for k,mask in [(0,1<<32),(2,1<<32),(2,1<<16),(2,1<<24),(2,1<<26),(8,1<<31),(8,1<<16),(8,1<<28),(3,1),(5,1<<40),(9,1),(10,1<<32),
                       (12,0x100),(13,0x200<<32),(15,0x800)]:
            bad=r['words'].copy()
            bad[k]^=mask
            reject(lambda:check(bad))
        reject(lambda:decode(r['words'],data,'A','0x1c9',version,span,0,band=band))
        reject(lambda:decode(r['words'],data,'A','0x1c8',version,span,1378,band=band))

    for k in (9,12,360,363,512,515,520,671,16777728,33554444,50332319,83886592,184549923,201327263,67109379,93913600,243794403,77856798,13107225,1536,2563,93916672):
        raw=(path/f'model-{k}.fixture').read_bytes()
        assert len(raw)==HEADER+106*PAGE
        held=[]
        proof=read_file(BytesIO(raw),retain=held)
        assert len(held)==2 and proof['summary']['seams']==1374 and proof['summary']['anchors']==2
        assert proof['receipt']['key']==k and proof['receipt']['records']==2
        if (k>>10)&3:
            old=header(raw)
            old['source']['receipt'][2]^=k&3072
            reject(lambda:read_file(BytesIO(alter(old)+raw[HEADER:])))
        assert proof['summary']['physicalReads']==(1380 if k==9 else 1378)
        assert proof['referenceTicks'][1]-proof['referenceTicks'][0]==468750
        initial=header(raw)
        # Match the exact filenames written by the driver session, including
        # the ADC readback. The single-file decoder alone never opens these.
        src=initial['source']
        class Archive:
            version=src['table']['version']
            def read(self,key):
                return {'A-calibration':src['table'],'A-adc-trim':src['trim'],'A-front':src['front']}[key]
        assert read_file(BytesIO(raw),session=(Archive(),'A',proof['receipt']))==proof
        corruptions(raw,initial,b'SD200I01',read_file,reject)
        del raw,held
    print(f'Input audit: 24540 expiries, 44 recorded slots, {failures} corruptions rejected')


if __name__=='__main__':
    main(Path(sys.argv[1]))
