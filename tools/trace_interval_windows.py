"""Replay a single-card C++ long-wait train in NI 26.8's offline model.
The inputs are synthetic timestamp receipts. The original interval write,
all record origins and selected or complete read commands are compared.
"""
import argparse
import gc
import hashlib
import json
from pathlib import Path
import struct
import sys

from trace_segmented import controller, positions, walk


def replay(log, executable, exhaustive):
    combinations={(ms,n,h) for ms,options in (
        (100,{2:4,4:4,8:3,16:2}), (200,{2:4,4:4,8:4,16:3}))
        for n,maximum in options.items() for h in range(1,maximum+1)}
    audited=[]
    for line in log.read_text().splitlines():
        if not line.startswith('DELAY '):
            continue
        w,n,pre,elapsed,lo,hi,*payload=map(int,line.split()[1:])
        ms=100*w
        assert w in (1,2) and n in (2,4,8,16) and len(payload)==6*n
        assert 60<=lo<hi<=200 and ms*900<=elapsed<ms*1000
        words,expected=payload[:5*n],payload[5*n:]
        tags={i:[] for i in (2,3,4,5,7)}
        for word in words:
            tag,value=divmod(word,1<<61)
            assert tag in tags and value>0
            tags[tag].append(value)
        assert all(len(v)==n for v in tags.values()) and tags[3]==tags[7]
        gaps=[b-a for a,b in zip(tags[3],tags[3][1:])]
        assert len(set(gaps))==1
        ticks=gaps[0]
        h=(390625,781250,1562500,3125000).index(ticks)+1
        assert pre==h%4 and (ms,n,h) in combinations
        combinations.remove((ms,n,h))
        first=tags[3][0]-tags[2][0]
        total=ticks*(n-1)
        assert first==min(7031250 if w==1 else 18906250,(14218750 if w==1 else 29062500)-total)
        assert first+total+(330001-(160000 if not pre else 82498*pre))<=157*elapsed+512
        rows=[[0,ref,fine,start,sync,8*stop]
              for start,ref,stop,fine,sync in zip(*(tags[k] for k in (2,3,4,5,7)),strict=True)]
        tdc=(hi,lo)
        scale=16*(hi-lo)
        intervals=(ticks*scale,0,257*scale)
        q,setup=controller(n,True,pre,tdc=tdc,intervals=intervals)
        assert [(a,x) for op,a,x in setup if op=='W' and a in (0x201cc,0x201c8,0x201d0)]==[
            (0x201cc,ticks),(0x201c8,0),(0x201d0,257)]
        starts=positions(q,n,True,words,rows,pre,tdc=tdc)
        assert starts==expected
        result=walk(q,n,True,words,rows,starts,executable,exhaustive,pre,
                    tdc=tdc,intervals=intervals,wait_ms=ms)
        assert result['dmaCalls']==689*n+result['splitFrames']
        assert not exhaustive or result['fetches']==result['dmaCalls']
        audited.append(dict(waitMS=ms,holdoffTicks=ticks,referenceGaps=n-1,origin=pre,
                            records=n,firstReferenceTicks=first,lastReferenceTicks=first+total,
                            eventSHA256=hashlib.sha256(struct.pack('<%dQ'%len(words),*words)).hexdigest(),
                            **result))
        del q
        gc.collect()
    assert not combinations
    totals={key:sum(r[key] for r in audited) for key in
            ('records','referenceGaps','dmaCalls','splitFrames','fetches','readoutOperations')}
    assert (totals['records'],totals['referenceGaps'])==(184,156)
    return dict(ni='26.8',source='simulation',physicalDMA=False,triggerTimingVerified=False,
                allFrames=exhaustive,tests=audited,totals=totals)


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('packages',type=Path)
    p.add_argument('executable',type=Path)
    p.add_argument('log',type=Path)
    p.add_argument('--all',action='store_true')
    args=p.parse_args()
    if not __debug__:
        p.error('assertions must be enabled')
    data=replay(args.log,args.executable.resolve(),args.all)
    print(json.dumps(data,indent=2))
    print(data['totals'],file=sys.stderr)
