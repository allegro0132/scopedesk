"""Check for a 1 kHz rectangular response in saved 5160 ADC groups.

This is an offline test of consistency with a proposed signal. It cannot
establish the source, jack assignment, voltage, or absolute timebase.
"""
import argparse
from array import array
from hashlib import sha256
from itertools import chain
import json
from pathlib import Path
import re
import sys

if __package__:
    from . import verify_ring as ring
    from .verify_session import require, check
    from .verify_stream import reconstruct, VERSIONS
else:
    import verify_ring as ring
    from verify_session import require, check
    from verify_stream import reconstruct, VERSIONS


class Lane:
    """Track crossing positions continuously across chunk boundaries."""
    def __init__(self, seed, nominal):
        counts=[0]*1024
        for value in seed:
            counts[value+512]+=1
        n=sum(counts)
        def rank(index):
            for code,hits in enumerate(counts,-512):
                if index<hits:
                    return code
                index-=hits
            raise ValueError("empty ADC distribution")
        self.nominal=nominal
        self.low=rank(n//4)
        self.high=rank(3*n//4)
        span=self.high-self.low
        self.tolerance=max(3,span*12//100)
        self.negative=self.low+span*35//100
        self.positive=self.high-span*35//100
        self.state=None
        self.first=self.last=self.fall=None
        self.groups=self.clipped=self.plateau=self.cycles=self.high_time=0
        self.duration=self.worst_period=self.worst_width=0

    def update(self, data):
        low,high,tol=self.low,self.high,self.tolerance
        left,right=self.negative,self.positive
        # Equal thresholds on a flat or disconnected input would manufacture
        # edges on successive samples. Do not assign a frequency to noise.
        if high-low<16:
            self.groups+=len(data)
            self.clipped+=data.count(-32768)+data.count(32704)
            self.plateau+=sum(abs((x>>6)-low)<=tol or abs((x>>6)-high)<=tol for x in data)
            return
        state=self.state
        first,last,fall=self.first,self.last,self.fall
        cycles,width,time=self.cycles,self.high_time,self.duration
        worst_period,worst_width=self.worst_period,self.worst_width
        clipped,plateau,n=self.clipped,self.plateau,self.groups
        nominal=self.nominal
        for v in data:
            level=v>>6
            if level in (-512,511):
                clipped+=1
            if abs(level-low)<=tol or abs(level-high)<=tol:
                plateau+=1
            if state is not True and level>=right:
                if state is False:
                    if last is not None:
                        period=n-last
                        high_groups=fall-last
                        cycles+=1
                        time+=period
                        width+=high_groups
                        worst_period=max(worst_period,abs(period-nominal))
                        worst_width=max(worst_width,abs(high_groups-period/2))
                    else:
                        first=n
                    last=n
                state=True
            elif state is not False and level<=left:
                fall=n
                state=False
            n+=1
        self.groups,self.clipped,self.plateau=n,clipped,plateau
        self.state,self.first,self.last,self.fall=state,first,last,fall
        self.cycles,self.high_time,self.duration=cycles,width,time
        self.worst_period,self.worst_width=worst_period,worst_width

    def result(self, lane):
        problems=[]
        mean=self.duration/self.cycles if self.cycles else None
        duty=self.high_time/self.duration if self.duration else None
        if self.high-self.low<16:
            problems.append('insufficient_level_separation')
        if self.plateau*10<9*self.groups:
            problems.append('unstable_plateaus')
        if self.clipped*500>self.groups:
            problems.append('possible_clipping')
        if self.cycles<8:
            problems.append('too_few_cycles')
        if self.duration+2*self.nominal<self.groups:
            problems.append('partial_activity')
        if mean is not None:
            if abs(mean-self.nominal)>self.nominal*0.01 or self.worst_period>self.nominal*0.05:
                problems.append('period_out_of_range')
            if not 0.45<=duty<=0.55 or self.worst_width>self.nominal*0.08:
                problems.append('duty_out_of_range')
        return dict(lane=lane,candidate=not problems,reasons=problems,groups=self.groups,
                    lowQuartileCode=self.low,highQuartileCode=self.high,
                    plateauFraction=self.plateau/self.groups,railSamples=self.clipped,
                    firstRisingGroup=self.first,lastRisingGroup=self.last,completeCycles=self.cycles,
                    meanPeriodGroups=mean,nominalHz=(1000*self.nominal/mean if mean else None),
                    dutyFraction=duty,worstPeriodErrorGroups=self.worst_period if self.cycles else None,
                    worstWidthErrorGroups=self.worst_width if self.cycles else None)


def bounds(ns, width=None):
    """Retained group count and largest physical payload for each divider."""
    if ns in ring.TURN_PERIOD.values():
        candidates={ring.bulk_size(n):n for n,p in ring.TURN_PERIOD.items() if p==ns}
        options=candidates.keys()
        require(width is None or width in options, "unsupported bulk width")
        stride=(min(options) if width is None else width)-ring.OVERLAP
        groups=stride//8
        seconds=ring.bulk_seconds(candidates[stride+ring.OVERLAP])
        blocks=(seconds*1_000_000_000+groups*ns-1)//(groups*ns)
        return blocks*groups,stride
    require(ns in ring.PERIOD_NS.values(),'unsupported group period')
    return 46875*3840,(2 if ns==400 else 1)*ring.STEP


def analyze(chunks,period_us,expected_groups,digest,*,width=None):
    require((type(period_us) is int and period_us in (1,2,4,5,10)) or
            (type(period_us) is float and (period_us in (0.4,0.6) or
             any(period_us==ns/1000 for ns in ring.TURN_PERIOD.values()))),'unsupported group period')
    ns=round(period_us*1000)
    maximum,stride=bounds(ns,width)
    require(type(expected_groups) is int and 0<expected_groups<=maximum,'unsupported group count')
    nominal=1_000_000/ns if 1_000_000%ns else 1_000_000//ns
    it=iter(chunks)
    sample=bytearray()
    seed_limit=min(expected_groups,(32_000_000+ns-1)//ns)
    # Never restart the edge counter when a window ends. Include the full
    # first block even if it straddles the chosen quantile seed.
    while len(sample)<seed_limit*8:
        chunk=next(it,None)
        require(chunk and len(chunk)%8==0 and len(chunk)<=stride,'missing or partial ADC groups')
        sample.extend(chunk)
    require(len(sample)<=expected_groups*8,'wrong sample count')
    def words(data):
        a=array('h',data)
        if sys.byteorder!='little':
            a.byteswap()
        return a
    initial=words(sample[:seed_limit*8])
    lanes=[Lane((x>>6 for x in initial[j::4]),nominal) for j in range(4)]
    h=sha256()
    count=0
    for data in chain((sample,),it):
        require(data and len(data)%8==0 and (data is sample or len(data)<=stride),'partial or oversized ADC groups')
        require(not data[::2].translate(ring.ALIGN).strip(b'\0'),'unaligned ADC words')
        h.update(data)
        count+=len(data)//8
        require(count<=expected_groups,'extra ADC groups')
        values=words(data)
        for k,reader in enumerate(lanes):
            reader.update(values[k::4])
    require(count==expected_groups and h.hexdigest()==digest,'changed ADC payload')
    rows=[v.result(i) for i,v in enumerate(lanes)]
    matching=[r['lane'] for r in rows if r['candidate']]
    return dict(groups=count,nominalGroupPeriodUS=period_us,nominalPeriodGroups=nominal,
                retainedSHA256=digest,candidateLanes=matching,lanes=rows)


def analyze_member(path,info,divider):
    # Only the complete recording reader supplies these sizes and digests.
    # Keep the readback bounded, without merging overlap or the two clocks.
    width=info.get('windowBytes',ring.SIZE)
    seconds=info['requestedSeconds']
    stride=width-ring.OVERLAP
    ns=divider*4//5
    if width in (ring.BULK_SIZE,ring.LARGE_SIZE,ring.EIGHT_SIZE):
        matches=[n for n,p in ring.BULK_PERIOD.items() if ns==p and
                 width==ring.bulk_size(n) and seconds==ring.bulk_seconds(n)]
        require(len(matches)==1 and stride==bounds(ns,width)[1],'bulk window or duration')
        circular=matches[0] in ring.TURN_PERIOD
    else:
        require((width==ring.SIZE or (width==ring.DOUBLE_SIZE and seconds==1))
                and ns==ring.PERIOD_NS[seconds],'recording window or duration')
        circular=seconds in ring.FLOW_PROFILES
    require(divider*4==ns*5,'invalid stream divider')
    frame_size=width+ring.FIXED.size+ring.TAIL.size
    def read():
        full=sha256()
        with path.open('rb') as f:
            full.update(f.read(ring.HEADER))
            carry=b''
            for i in range(info['frames']):
                frame=f.read(frame_size)
                require(len(frame)==frame_size,'truncated window')
                full.update(frame)
                kept,carry=ring.logical_block(i,circular,frame[ring.FIXED.size:-ring.TAIL.size],carry,stride)
                if kept:
                    yield kept
            require(not carry,'incomplete circular window')
            require(not f.read(1) and full.hexdigest()==info['fileSHA256'],'stream changed during analysis')
    return analyze(read(),ns/1000 if ns%1000 else ns//1000,info['groups'],info['retainedSHA256'],width=width)


def from_stream(path,fixture=False):
    report,fields,info=ring.inspect(path,fixture)
    result=analyze_member(path,info,fields['StreamDivisor'])
    return report['probeVersion'],report['origin'],{report['card']:result}


def from_duo(path,fixture=False):
    if __package__:
        from .verify_duo import verify
    else:
        from verify_duo import verify
    proof=verify(path,fixture=fixture)
    index=proof['index']
    rows={}
    for name in 'AB':
        rows[name]=analyze_member(path.with_name(name+'.pxstream'),proof['cards'][name],index['divisor'])
    require(path.stat().st_size<=4096 and sha256(path.read_bytes()).hexdigest()==proof['manifestSHA256'],
            'paired manifest changed during analysis')
    return index['probeVersion'],index['origin'],rows


def from_short(path):
    require(0<path.stat().st_size<=4*1024*1024,'manifest size')
    data=path.read_bytes()
    m=json.loads(data)
    v=m['probeVersion']
    require(type(v) is int and v in VERSIONS and v>=70 and path.name==f"v{v}-session.json",'version')
    check(m,'stream session',mode='continuous',referenceSource='PXI_Clk10',round=1,
          synchronized=False,calibrated=False,timebaseVerified=False)
    require(m['source'] in ('directDMA','driverCache') and set(m['cards'])=={'A','B'},'wrong mode')
    ids=set()
    results={}
    for name in 'AB':
        card=m['cards'][name]
        compact=card['streamBlocks']
        rid=card['registryID']
        require(set(card)=={'registryID','streamBlocks'} and re.fullmatch(r'0x[1-9a-f][0-9a-f]{0,15}',rid)
                and rid not in ids and compact['registryID']==rid and len(compact['windows'])==264,'invalid card')
        ids.add(rid)
        for part,n in (('blocks',264*ring.STEP),('tail',ring.OVERLAP)):
            p=path.parent/f'v{v}-{name}-{part}.raw'
            require(p.stat().st_size==n,'wrong raw size')
        raw,_=reconstruct(path.parent,v,name,compact)
        pieces=(raw[i:i+ring.STEP] for i in range(0,len(raw),ring.STEP))
        results[name]=analyze(pieces,1,compact['groups'],compact['sha256'])
    require(data==path.read_bytes(),'manifest changed during analysis')
    return v,m['source'],results


def evaluate(path,fixture=False):
    if path.suffix=='.pxstream':
        version,origin,rows=from_stream(path,fixture)
    elif path.suffix=='.pxduo':
        version,origin,rows=from_duo(path,fixture)
    else:
        require(not fixture and path.suffix=='.json','expected a stream, paired stream or short recording manifest')
        version,origin,rows=from_short(path)
    return dict(probeVersion=version,source=origin,referenceHz=1000,calibrated=False,
                physicalChannelsVerified=False,timebaseVerified=False,sourceVerified=False,
                synchronized=False,cards=rows)


if __name__=='__main__':
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument('path',type=Path)
    cli.add_argument('--fixture',action='store_true',help='require synthetic data instead of a direct stream')
    args=cli.parse_args()
    try:
        print(json.dumps(evaluate(args.path,args.fixture),indent=2,allow_nan=False))
    except (KeyError,IndexError,ValueError,TypeError,AttributeError,OSError,OverflowError) as error:
        sys.exit("cannot analyze recording: "+str(error))

