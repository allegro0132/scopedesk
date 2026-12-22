"""Check mode-4 high-impedance coupling with NI 26.8 in private memory.

Each card supplies its two independent numeric rows. The NI kernel runs
on the existing virtual PCI bus. Only the input part of the commissioning
trace is relevant here. Other operands belong to the test environment.
"""
import argparse
import gc
from hashlib import sha256
from itertools import product
import json
from pathlib import Path
import struct
from trace_ac_alias import verify as alias
from trace_control_plan import mapping, Key, HIGH_Z, AC, DC
from trace_frontend_commit import verify as kernel
from trace_offset_builder import Offset
from verify_calibration import validate
from verify_manual import centers


def compare(root, data, card, rows, bus):
    expert=Offset((root/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes())
    entries, slopes, _=mapping()
    digest=sha256()
    checks=commands=inputs=cases=0
    sample_positions={(0,0),(-4,4),(4,-4),(1,-2),(-3,1)}
    def read(pos,kind='f'):
        return struct.unpack_from('<'+kind,data,pos)[0]
    for mv,band in product((50,100,200,500,1000,2000,5000,10000,20000,50000),(20,175,300)):
        span=mv/1000.
        codes={}
        for ch,ac in product(range(2),repeat=2):
            expected,relay=rows[mv,band,0],rows[mv,band,ac]
            assert expected[7]==relay[7] and relay[8]==2*(1-ac)
            mid,zero=[entries[Key(k,ch,4,HIGH_Z,DC,band,mv)] for k in (11,13)]
            terms={114:read(slopes[2*ch,HIGH_Z,span]),11:read(mid,'I'),13:read(zero)}
            for n in range(-4,5):
                codes[ch,ac,n]=expert.evaluate(ch,span,span*n/32,float(HIGH_Z),
                                                band*1e6,AC if ac else DC,terms)
                assert codes[ch,ac,n]==codes[ch,0,n]
                inputs+=1
        for a,b in product(range(-4,5),repeat=2):
            offsets,caps,_,_=centers(data,mv,band,(a,b))
            for mask in range(4):
                bits=[mask&1,mask>>1]
                pair=[rows[mv,band,i] for i in bits]
                assert offsets==[codes[i,bits[i],v] for i,v in enumerate([a,b])]
                latches=[pair[0][8],pair[0][8]|pair[1][8]<<2]
                assert latches==[0 if mask&1 else 2,10-2*bits[0]-8*bits[1]]
                digest.update(struct.pack('<IIiiI4I2IQ',mv,band,a,b,mask,*offsets,*caps,*latches,pair[0][7]))
                cases+=1
                if not bus or (a,b) not in sample_positions:
                    continue
                if commands%16==0:
                    gc.collect()
                trace=[]
                checks+=kernel(root,pair,mask&1,mask>>1,route=10,input_codes=list(zip(offsets,caps)),trace=trace)
                assert [v for op,v in trace if op==0x25e0701]==latches
                commands+=1
    assert cases==9720 and inputs==1080 and commands==(600 if bus else 0)
    return dict(card=card,inputs=inputs,pairedPositions=cases,commits=commands,
                kernelChecks=checks,comparisonSHA256=digest.hexdigest(),tableSHA256=sha256(data).hexdigest())


if __name__=='__main__':
    if not __debug__:
        raise SystemExit('requires assertion checks')
    p=argparse.ArgumentParser()
    p.add_argument('ni',type=Path)
    p.add_argument('archive',type=Path)
    p.add_argument('--session',type=int,required=True)
    p.add_argument('--bus',action='store_true')
    opt=p.parse_args()
    source=Path(__file__).resolve().parents[1]/'tests/tomic-frontend.json'
    raw=json.loads(source.read_bytes())['rows']
    rows={(int(v[1]*1000),v[3] or 300,v[4]):v for v in raw if v[0]==HIGH_Z}
    assert len(raw)==102 and len(rows)==60
    aliases=alias(str(opt.ni))
    assert aliases==198
    boards=[]
    seen=set()
    for name in 'AB':
        report=json.loads((opt.archive/f'v{opt.session}-{name}-calibration.json').read_bytes())
        rid=report['registryID']
        assert rid not in seen
        seen.add(rid)
        data=validate(report,name,rid,opt.session)
        boards.append(compare(opt.ni,data,name,rows,opt.bus))
    print(json.dumps(dict(boards=boards,sourceSession=opt.session,highZReferences=aliases,
                          physicalInputsVerified=False,deviceAccess=False),sort_keys=True,indent=2))
