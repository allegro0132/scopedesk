"""Check SD200 stream cursor fits against archived counters and host timestamps.

No active acquisition. No claim that the Mac is an absolute time reference.
"""
import argparse
from fractions import Fraction
from functools import reduce
from hashlib import sha256
import json
import math
from pathlib import Path
import struct
import subprocess

ROOT=Path(__file__).resolve().parents[1]
HEADER=16384
FRAME=31312


def require(ok,reason):
    if not ok:
        raise ValueError(reason)


def measure(path,frames,frame_hash,divisor):
    """Recompute directly from each frame. Use integer sufficient statistics
    for twice the host time in us versus the raw write position in bytes."""
    starts=(8738,17479,26220,34961,43702)
    flow=(7813<frames<=46890 and divisor in (1250,6250) and
          not any(k<frames<k+4 for k in starts))
    require((1<=frames<=7813 or flow) and divisor in (15,20,25,30,40,50,80,100,125,500,750,1250,2500,5000,6250,12500),'unsupported geometry')
    digest=sha256()
    points=[]
    span=0
    with path.open('rb') as data:
        magic=data.read(8)
        wide=magic==b'SD200R02'
        eight=magic==b'SD200R06'
        large=eight or magic==b'SD200R05'
        long_bulk=large or magic==b'SD200R04'
        bulk=long_bulk or magic==b'SD200R03'
        if large:
            starts=tuple((k<<28)//(7864320 if eight else 1966080)+3*(k-1) for k in range(1,8))
            flow=not any(k<frames<k+4 for k in starts)
            limits={50:108,25:219,20:276,15:91} if eight else {40:518,30:691,25:829,20:1039}
            require(flow and frames<=limits.get(divisor,0),'large clock sequence')
        elif long_bulk:
            starts=(546,1095)
            flow=not any(k<frames<k+4 for k in starts)
            require(flow and frames<={125:655,100:817,80:1021,50:1634}.get(divisor,0),'bulk clock sequence')
        require((magic==b'SD200R01' and divisor>=500) or (wide and divisor==500 and frames<=326)
                or long_bulk or (bulk and frames<={125:163,100:204,80:255,50:407}.get(divisor,0)),'clock frame format')
        frame_length=7864912 if eight else 1966672 if large else 492112 if bulk else 62032 if wide else FRAME
        step=7864320 if eight else 1966080 if large else 491520 if bulk else 61440 if wide else 30720
        data.seek(HEADER)
        for i in range(frames):
            frame=data.read(frame_length)
            require(len(frame)==frame_length,'missing frame')
            digest.update(frame)
            index,offset,_,_,a,b,p,done,state,status=struct.unpack_from('<10I',frame)
            address=i*step
            if flow and i>=starts[0]:
                turns=sum(i>=k+4 for k in starts)
                part=i-starts[turns] if turns<len(starts) else -1
                address=((1<<28)-step-256 if part in (0,1) else 0 if part in (2,3)
                         else (i-3*turns)*step-turns*(1<<28))
            require(index==i and offset==address and a<=b and done==0 and state==5 and not status&256,
                    'invalid cursor or sequence')
            span=max(span,b-a)
            points.append((a+b,p))
        require(not data.read(1) and digest.hexdigest()==frame_hash,'invalid length or digest')
    times,values=zip(*points)
    x,y=sum(times),sum(values)
    n=frames
    xx=n*sum(t*t for t in times)-x*x
    xy=n*sum(t*p for t,p in points)-x*y
    # A 600 ns period has a nonintegral rate. Keep the reference
    # rational until the final comparison with the host's Double.
    nominal=Fraction(1_250_000_000,divisor)
    result=dict(firstMidUS=times[0]/2,lastMidUS=times[-1]/2,latches=n,nominalGroupsPerSecond=float(nominal),
                maxReadUS=span,cursorQuantumBytes=reduce(math.gcd,values))
    if n>=3 and times[-1]>times[0] and values[-1]>values[0] and xx and xy>0:
        rate=Fraction(250000*xy,xx)
        end=Fraction(250000*(values[-1]-values[0]),times[-1]-times[0])
        # Fitted line passes through the mean. Convert bytes to groups.
        res=[((n*p-y)*xx-(n*t-x)*xy)/(8*n*xx) for t,p in points]
        result['fit']=dict(groupsPerSecond=float(rate),relativePPM=float((rate/nominal-1)*10**6),
                           endpointPPM=float((end/nominal-1)*10**6),maxResidualGroups=max(map(abs,res)),
                           rmsResidualGroups=math.sqrt(math.fsum(r*r for r in res)/n))
    return result


def compare(path,row,frames,frame_hash,divisor):
    values=measure(path,frames,frame_hash,divisor)
    require(row['frameSHA256']==frame_hash and row['divisor']==divisor and row['timebaseVerified'] is False,
            'report identity')
    for name,value in values.items():
        if name!='fit':
            require(row[name]==value,name)
    require(('fit' in row)==('fit' in values),'fit availability')
    for name,x in values.get('fit',{}).items():
        require(math.isclose(row['fit'][name],x,rel_tol=1e-12,abs_tol=1e-6),name)


def main():
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('--root',type=Path,default=ROOT/'build')
    ap.add_argument('--host',type=Path,help='run local PXIeHost stream-clock for each file')
    ap.add_argument('--raw',action='store_true',help='also verify frame hashes and recompute the fits')
    args=ap.parse_args()
    report={} if args.host else json.loads((ROOT/'docs'/'stream-clock.json').read_bytes())
    for version in (86,87):
        original=json.loads((ROOT/'docs'/f'v{version}-session.json').read_bytes())
        for label,record in original.get('stream',original)['cards'].items():
            card=label[0]
            name=f'v{version}-ring{label[1:]}/{card}.pxstream'
            path=args.root/name
            if args.host:
                report[name]=json.loads(subprocess.check_output([args.host,'stream-clock',path],timeout=180))
            row=report[name]
            expected=dict(version=version,card=card,origin='directDMA',divisor=record['divisor'],
                          latches=record['frames'],frameSHA256=record['frameSHA256'],
                          nominalGroupsPerSecond=1_250_000_000/record['divisor'],timebaseVerified=False)
            require(all(row[k]==v for k,v in expected.items()),name)
            fit=row['fit']
            require(all(math.isfinite(v) for v in fit.values()) and
                    math.isclose(fit['relativePPM'],1e6*(fit['groupsPerSecond']/row['nominalGroupsPerSecond']-1),
                                 abs_tol=1e-6) and 0<=fit['rmsResidualGroups']<=fit['maxResidualGroups'],name)
            if args.raw or args.host:
                compare(path,row,record['frames'],record['frameSHA256'],record['divisor'])
    require(len(report)==8,'expected eight sessions')
    if args.host:
        print(json.dumps(report,allow_nan=False,sort_keys=True,indent=2))
    else:
        print('Eight stream fits checked', 'including all raw cursors' if args.raw else 'against v86/v87 summaries')


if __name__=='__main__':
    main()

