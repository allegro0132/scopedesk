"""Verify four explicit captures. No device, firmware or driver is opened."""
from hashlib import sha256
import io
import json
from pathlib import Path
import struct
import sys

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_input import HEADER, PAGE, SERIES, canonical, read_file, target, verify_series


def verify(root,depth=2):
    paths=[root/f'pair-{n}.fixture' for n in range(1,5)]
    counts=errors=0

    def reject(fn,*args):
        nonlocal errors
        try:
            fn(*args)
        except ValueError:
            errors+=1
        else:
            raise AssertionError('invalid series context accepted')

    result=verify_series(paths)
    assert result['totalRecords']==4*depth and len(result['rounds'])==4
    assert sum(row['pages'] for row in result['rounds'])==212*depth
    assert [row['receiverReady'] for row in result['rounds']]==[True,True,True,False]
    for invalid in ([],paths[1:],paths+[paths[0]],paths[0:1]*2,paths[:1]+paths[2:],paths[::-1]):
        reject(verify_series,invalid)

    last=0
    stale=None
    for i,path in enumerate(paths,1):
        buf=io.BytesIO(path.read_bytes())
        report=read_file(buf)
        assert report['receipt']==json.loads((root/f'pair-{i}.json').read_bytes())
        assert report['summary']['pages']==53*depth and report['summary']['retainedBytes']==21119488*depth
        counts+=report['summary']['retainedBytes']//2
        ticks=report['referenceTicks']
        assert len(ticks)==depth
        first=ticks[0]
        if depth in (2,4,8):
            assert all(t2-t1==(781250 if depth==8 else 1562500) for t1,t2 in zip(ticks,ticks[1:]))
        buf.seek(0)
        header=buf.read(HEADER)
        size=struct.unpack_from('<Q',header,8)[0]
        obj=json.loads(header[48:48+size])
        v=obj['source']['receipt']
        version=obj['source']['table']['version']
        assert target(v[0],version)==depth and v[0]&SERIES
        padding=48+5*depth
        initial,previous=divmod(v[padding],1<<61)
        assert initial==(depth.bit_length() if i in (2,4) else 0) and previous==last
        reject(target,v[0],167 if depth==2 else 266)
        reject(target,v[0],version,False)
        reject(target,v[0] | (128<<32),version)
        reject(target,v[0] & ~(7<<36),version)

        # Repair the header SHA after each change. The semantic checks
        # must hold even if the checksum and length are self-consistent.
        def replace(index,value):
            original=v[index]
            v[index]=value
            raw=canonical(obj)
            v[index]=original
            buf.seek(0)
            changed=header[:8]+struct.pack('<Q',len(raw))+sha256(raw).digest()+raw
            buf.write(changed.ljust(HEADER,b'\x00'))
            buf.seek(0)
            reject(read_file,buf)
            buf.seek(0)
            buf.write(header)

        replace(0,v[0]^SERIES)
        replace(0,v[0]^(1<<36))
        replace(padding,previous|(7<<61))
        if last:
            replace(padding,0)
            replace(padding,first)
            replace(padding,last+1)
            replace(padding+2,64)
        last=ticks[-1]
        buf.seek(HEADER)
        page=buf.read(PAGE)
        if stale is not None:
            buf.seek(HEADER)
            buf.write(stale)
            buf.seek(0)
            reject(read_file,buf)
        stale=page
        buf.close()
    assert counts==42238976*depth and errors==49
    print('Independent review:',counts,'codes, four ordered captures,',errors,'rejections')


if __name__=='__main__':
    if not __debug__ or len(sys.argv) not in (2,3):
        sys.exit('usage: python3 -B tests/verify_series.py FIXTURE_DIRECTORY [DEPTH]')
    verify(Path(sys.argv[1]),int(sys.argv[2]) if len(sys.argv)==3 else 2)
