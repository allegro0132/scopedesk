"""Compare 1× fixed-center estimates with NI's unaveraged integer path."""
import argparse
from hashlib import sha256
import json
import math
from pathlib import Path
import struct

from trace_control_plan import mapping, Key, HIGH_Z, DC
from trace_offset_builder import Offset
from trace_edge_levels import fp
from trace_vertical_scale import Scaling
from verify_calibration import validate
from verify_levels import levels


def check(data,scale,offset,table):
    rows,gains,_=mapping()
    result=[]
    def load(pos,kind='f'):
        return struct.unpack_from('<'+kind,data,pos)[0]
    for mv in (1000,2000,5000,10000):
        for band in (20,175,300):
            info=dict(front=dict(rangeMV=mv,filterMHz=band),data=data,name=table['card'],
                      rid=table['registryID'],tableHash=table['sha256'],version=table['version'],origin='replay')
            internal=levels(info,dict(key=9))['scales']
            for i,s in enumerate(internal):
                mid,actual,zero=[rows[Key(f,i,4,HIGH_Z,DC,band,mv)] for f in (11,12,13)]
                span=mv/1000.
                values={114:load(gains[2*i,HIGH_Z,span]),11:load(mid,'I'),13:load(zero)}
                requested=offset.evaluate(i,span,0.,float(HIGH_Z),band*1e6,DC,values)
                intercept=fp(offset.writes[0x198])
                assert requested==s['offsetDAC'] and intercept*1000==s['zeroMV']
                a=scale.calculate(load(actual),intercept)
                b=scale.calculate(load(actual),intercept,2,0x27e1)
                assert a[:2]==a[2:] and b[:2]==b[2:]
                assert a[0]*1000==s['mvPerCode'] and a[0]==64*b[0] and a[1]==b[1]==intercept
                digest=sha256()
                error=0.
                for q in range(-512,512):
                    volts=a[1]+q*a[0]
                    assert volts==b[1]+(q<<6)*b[0]
                    guess=s['zeroMV']+q*s['mvPerCode']
                    assert math.isclose(volts*1000,guess,rel_tol=1e-14,abs_tol=2e-12)
                    error=max(error,abs(guess-volts*1000))
                    digest.update(struct.pack('<hd',q,volts))
                result.append(dict(input=i,rangeMV=mv,bandMHz=band,
                                   scalingSHA256=digest.hexdigest(),roundoffMV=error))
    return result


def main():
    if not __debug__:
        raise SystemExit('run with assertions enabled')
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('ni',type=Path)
    p.add_argument('archive',type=Path)
    p.add_argument('--session',type=int,required=True)
    args=p.parse_args()
    blob=(args.ni/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes()
    offset=Offset(blob)
    scale=Scaling(args.ni)
    boards=[]
    ids=set()
    for n in 'AB':
        r=json.loads((args.archive/f'v{args.session}-{n}-calibration.json').read_bytes())
        ids.add(r['registryID'])
        data=validate(r,n,r['registryID'],args.session)
        cases=check(data,scale,offset,r)
        assert len(cases)==24
        boards.append(dict(card=n,tableSHA256=sha256(data).hexdigest(),cases=cases))
    assert len(ids)==2
    print(json.dumps(dict(session=args.session,boards=boards,voltageVerified=False,
                          physicalInputsVerified=False,checked=49152),sort_keys=True,indent=2))


if __name__=='__main__':
    main()
