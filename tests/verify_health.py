"""Compare every UI diagnosis with the independent typed-key audit."""
from pathlib import Path
from itertools import product
import math
import random
import struct
import subprocess
import sys

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.audit_tomic import inspect
from tools.calibration_map import HIGH_Z, RANGES_MV, control_keys, layout
from test_tomic_audit import numbers, packet

BITS = {'managerRange':1,'managerResidual':2,'previewGuard':3,'centerCode':4,
        'managerSlope':5,'managerMidpoint':6,'interval':11,'managerEndpoints':12,
        'offset':13,'gain':13,'phase':13,'width':14,'nonfinite':15}


def decode(report):
    issues = {}
    for issue in report['issues']:
        group, key = issue['group'], issue['setting']
        flags = 0
        for reason in issue['reasons']:
            bit = BITS[reason]
            if group=='comparator':
                if reason=='previewGuard':
                    bit=7
                if key.endswith('/high'):
                    bit+=3
            flags |= 1<<bit
        issues[group,key]=flags
    def flags(group,key):
        return issues.get((group,key),0)
    for ch,z,ac,bw,mv,edge in product((0,1),(50,HIGH_Z),(0,1),(20,175,0),RANGES_MV,(0,1)):
        if mv==631 or (z==50 and mv>5000):
            continue
        band=bw or (300 if z==HIGH_Z else 500)
        row='DC+AC' if z==HIGH_Z else 'AC' if ac else 'DC'
        direction='rising' if edge else 'falling'
        cap=20000 if z==50 or mv>=20000 else 2000 if mv>=2000 else 50
        yield (flags('tdc','interval') |
               flags('front',f'{ch}/{z}ohm/{row}/{band}MHz/{mv}mV') |
               flags('edgeDelay',f'{ch}/{10280 if edge else 10171}') |
               flags('vcap',f'{ch}/{cap}mV') |
               flags('comparator',f'{ch}/{direction}/low') |
               flags('comparator',f'{ch}/{direction}/high') |
               flags('adc',str(ch*2)) | flags('adc',str(ch*2+1)))


def cases():
    valid=numbers()
    yield valid
    clipped=valid.copy()
    # High-impedance full bandwidth 1 V. The residual is allowed by
    # the table limits but it would push the center beyond the DAC.
    struct.pack_into('<f',clipped,16656+4*(26*11+5),.09)
    struct.pack_into('<f',clipped,388+4*(8+5),1e6)
    yield clipped
    rng=random.Random(5160)
    keys=[(e.offset,e.tag) for e in layout() if e.key.mode==4 and e.key.field in (11,12,13)]
    keys.extend((p,k) for _,p,k,_ in control_keys())
    keys.extend((pos+4*i,1) for pos in (18048,18144,18240) for i in range(4))
    for i in range(32):
        data=valid.copy()
        for pos,kind in keys:
            if rng.randrange(4):
                continue
            if kind==1:
                v=rng.choice((0,1,512,1023,1024,1535,1536,2048,2560,2561,4095,65535,65536,0xffffffff))
                struct.pack_into('<I',data,pos,v)
            else:
                v=rng.choice((0.,-0.,.1,-.1,1.,1.5,-2.,999.,1000.,2000.,2640.,2641.,5000.,1.e5,
                              2.**-149,2.**100,math.nan,math.inf,-math.inf))
                struct.pack_into('<f',data,pos,v)
        struct.pack_into('<II',data,8040,(200,201,255,256)[i%4],(59,60,180,250)[i//4%4])
        yield data


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit("usage: python tests/verify_health.py build/tests/tomic_health")
    tables=list(cases())
    raw=subprocess.run([sys.argv[1],'--table'],input=b''.join(tables),
                       stdout=subprocess.PIPE,check=True,timeout=25).stdout
    actual=list(map(int,raw.splitlines()))
    expected=[flags for data in tables for flags in decode(inspect(packet(data)))]
    assert len(actual)==len(expected)==408*len(tables)
    for i,(x,y) in enumerate(zip(actual,expected)):
        assert x==y,(i//408,i%408,hex(x),hex(y))
    assert not any(actual[:408]) and all(any(x & (1<<bit) for x in actual) for bit in range(1,16))
    print('Calibration diagnostics:',len(actual),'UI masks match the independent report audit')

