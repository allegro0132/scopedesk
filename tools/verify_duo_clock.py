#!/usr/bin/env python3
"""Compare the two SD200 write cursors using the common host clock."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import struct
import sys

if __package__:
    from .verify_duo import verify
    from .verify_ring import HEADER, FRAME, require
else:
    from verify_duo import verify
    from verify_ring import HEADER, FRAME, require


def points(file,sha,delay,n):
    digest=hashlib.sha256()
    rows=[]
    with file.open('rb') as f:
        digest.update(f.read(HEADER))
        for _ in range(n):
            raw=f.read(FRAME)
            require(len(raw)==FRAME,'truncated frame')
            digest.update(raw)
            t,u,p=struct.unpack_from('<3I',raw,16)
            rows.append((t+delay,u+delay,p))
        require(f.read(1)==b'' and digest.hexdigest()==sha,'member changed')
    return rows


def fit(rows,left,right):
    # Time in half-microseconds and position in bytes. All regression
    # numerators are exact integers, independent of the Swift arithmetic.
    sample=[(a+b,p) for a,b,p in rows if left<=a<=b<=right]
    n=len(sample)
    if n<8:
        return None
    sx=sum(x for x,y in sample)
    sy=sum(y for x,y in sample)
    xy=n*sum(x*y for x,y in sample)-sx*sy
    xx=n*sum(x*x for x,y in sample)-sx*sx
    require(xy>0 and xx>0,'no forward progress')
    dy=sample[-1][1]-sample[0][1]
    dx=sample[-1][0]-sample[0][0]
    peak=max(abs((n*y-sy)*xx-xy*(n*x-sx)) for x,y in sample)/(n*xx*8)
    def low(t):
        return max(p for a,b,p in rows if b<=t)
    def high(t):
        return min(p for a,b,p in rows if a>=t)
    return dict(observations=n,maxReadUS=max(b-a for a,b,p in rows if left<=a<=b<=right),
                groupsPerSecond=xy*250000/xx,endpointGroupsPerSecond=dy*250000/dx,
                maxResidualGroups=peak,lowerAdvanceGroups=(low(right)-high(left))/8,
                upperAdvanceGroups=(high(right)-low(left))/8)


def evaluate(path,fixture=False):
    data=verify(path,fixture=fixture)
    index=data['index']
    arms=index['timing']['arms']
    n=index['timing']['windowsPerCard']
    origin=min(x['beginUS'] for x in arms)
    samples=[points(path.with_name(name+'.pxstream'),data['cards'][name]['fileSHA256'],
                    arms[j]['beginUS']-origin,n) for j,name in enumerate("AB")]
    require(path.stat().st_size<=4096 and hashlib.sha256(path.read_bytes()).hexdigest()==data['manifestSHA256'],
            'manifest changed')
    output={key:index[key] for key in ('probeVersion','origin','frameSHA256','divisor')}
    output.update(manifestSHA256=data['manifestSHA256'],windowsPerCard=n,triggerShared=index['timing']['triggerShared'],
                  phaseVerified=False,timebaseVerified=False,synchronized=False)
    t=max(r[0][1] for r in samples)
    u=min(r[-1][0] for r in samples)
    a,b=(fit(x,t,u) for x in samples)
    if a and b:
        def ppm(k):
            return 1e6*(b[k]/a[k]-1)
        output['comparison']=dict(commonBeginUS=t,commonEndUS=u,a=a,b=b,
            bOverAPPM=ppm('groupsPerSecond'),endpointBOverAPPM=ppm('endpointGroupsPerSecond'),
            fittedDifferenceGroups=(b['groupsPerSecond']-a['groupsPerSecond'])*(u-t)/1e6,
            lowerDifferenceGroups=b['lowerAdvanceGroups']-a['upperAdvanceGroups'],
            upperDifferenceGroups=b['upperAdvanceGroups']-a['lowerAdvanceGroups'])
    return output


def compare(actual,expected):
    if type(expected) is dict:
        require(type(actual) is dict and actual.keys()==expected.keys(),'unexpected fields')
        for k,v in expected.items():
            compare(actual[k],v)
    elif type(expected) is float:
        require(type(actual) in (int,float) and math.isfinite(actual)
                and math.isclose(expected,actual,rel_tol=1e-12,abs_tol=1e-6),'measurement mismatch')
    else:
        require(type(actual) is type(expected) and actual==expected,'incorrect provenance')


def main():
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument('manifest',type=Path)
    cli.add_argument('--fixture',action='store_true')
    cli.add_argument('--report',type=Path,help='verify a PXIeHost duo-clock report')
    args=cli.parse_args()
    result=evaluate(args.manifest,args.fixture)
    if args.report:
        require(args.report.stat().st_size<=16384,'report too large')
        compare(json.loads(args.report.read_bytes()),result)
    print(json.dumps(result,allow_nan=False,indent=2))


if __name__=='__main__':
    try:
        main()
    except (OSError,ValueError,KeyError,TypeError,ArithmeticError,struct.error,IndexError) as error:
        sys.exit(str(error))
