"""Compute single-slot throughput and bias response from saved evidence."""
import argparse
import json
from pathlib import Path
import statistics
import struct

if __package__:
    from .verify_session import require
    from .verify_stream import reconstruct, VERSIONS, BIAS, OVERLAP
    from .wave_codes import responsive_positions
else:
    from verify_session import require
    from verify_stream import reconstruct, VERSIONS, BIAS, OVERLAP
    from wave_codes import responsive_positions


def means(words, stride):
    require(len(words) >= stride and len(words)%stride==0, 'incomplete phase')
    return [statistics.fmean(words[j::stride]) for j in range(stride)]


def load(root, version, name):
    require(name in ('A','B') and version in VERSIONS, 'unknown stream')
    session=json.loads((root/f'v{version}-session.json').read_bytes())
    require(session['probeVersion']==version, 'wrong session')
    s=session['cards'][name]['streamBlocks']
    raw,_=reconstruct(root,version,name,s)
    return s, [x>>6 for (x,) in struct.iter_unpack('<h',raw)]


def offset(words, reference, step):
    require(len(words)*2%step==0 and step%64==0 and
            min(min(words),min(reference))>-512 and max(max(words),max(reference))<511,
            'incomplete or clipped stream')
    r4,r32=means(reference,4),means(reference,32)
    blocks=[words[k:k+step//2] for k in range(0,len(words),step//2)]
    require(len(blocks)>=2 and len(blocks)%2==0, 'need complete pairs of blocks')
    def delta(r,row):
        return [v-v0 for v,v0 in zip(means(row,len(r)),r)]
    d4=[delta(r4,row) for row in blocks]
    d32=[delta(r32,row) for row in blocks]
    pairs=[responsive_positions(d4[j:j+2],d32[j:j+2],2) for j in range(0,len(d4),2)]
    stable=pairs[0] if all(p==pairs[0] for p in pairs) else []
    report=dict(consistentModulo4Paths=stable, changesBy4=[round(x,4) for x in delta(r4,words)],
                blocks=len(blocks), subphases=32)
    if stable:
        active=[value for row in d32 for j,value in enumerate(row) if j%4 in stable]
        leakage=[abs(value) for row in d32 for j,value in enumerate(row) if j%4 not in stable]
        report.update(activeRange=[round(min(active),4),round(max(active),4)],
                      maximumLeakage=round(max(leakage),4))
    return report


def analyze(root, version, name):
    s,words=load(root,version,name)
    b=s['windows']
    step=VERSIONS[version][-1]
    p=s['fresh']
    q=b[-1]['after']
    def middle(x):
        return (x['beforeUS']+x['afterUS'])/2
    times=[x['endUS']-x['beginUS'] for x in b]
    gap=[x['before']['rawBytes']-64-(i+1)*step-OVERLAP for i,x in enumerate(b)]
    result=dict(probeVersion=version,card=name,groups=len(words)//4,matched=s['matched'],
                elapsedUS=s['elapsedUS'],retainedBytes=s['retainedBytes'],
                writerMBps=round((q['rawBytes']-p['rawBytes'])/(middle(q)-middle(p)),5),
                readerMBps=round(s['retainedBytes']/(b[-1]['endUS']-b[0]['beginUS']),5),
                transferOnlyMBps=round(s['retainedBytes']/sum(times),5),
                transferUS=[min(times),max(times)],leadBytes=[min(gap),max(gap)],
                firstLead=gap[0],lastLead=gap[-1],
                means=[round(x,4) for x in means(words,4)],channelMappingVerified=False,
                chronologicalOrderVerified=False,calibrated=False,synchronized=False)
    if version in BIAS:
        baseline,ref=load(root,63,name)
        require(s['registryID']==baseline['registryID'] and s['divisor']==baseline['divisor']
                and s['normalADC'] and baseline['normalADC'], 'different reference path')
        result.update(baseline=63,biasChannel=s['biasChannel'],biasCodes=[32768,33280,32768],
                      response=offset(words,ref,step))
    return result


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('version',type=int,choices=sorted(VERSIONS))
    parser.add_argument('--root',type=Path,default=Path(__file__).resolve().parents[1]/'docs')
    args=parser.parse_args()
    names='A' if args.version in (66,68) else 'AB'
    print(json.dumps([analyze(args.root,args.version,n) for n in names],indent=2))
