"""Audit decimated ADC codes and compare four disconnected position tests, offline."""
import argparse
from array import array
from collections import Counter
import json
import math
from pathlib import Path
import struct
import sys

if __package__:
    from .verify_duo import verify as verify_duo
    from .verify_ring import inspect, front_fields, pairs, STEP
    from .verify_levels import same
    from .verify_manual import positions, Key, HIGH_Z, DC
    from .verify_front_stream import verify_binding, validate, require, content
else:
    from verify_duo import verify as verify_duo
    from verify_ring import inspect, front_fields, pairs, STEP
    from verify_levels import same
    from verify_manual import positions, Key, HIGH_Z, DC
    from verify_front_stream import verify_binding, validate, require, content


def channel(column,counts,groups):
    require(sum(counts.values())==groups>0 and
            all(type(q) is int and -32768<=q<=32767 and not q%64 and
                type(n) is int and n>0 for q,n in counts.items()),'invalid ten-bit code')
    total=sum((raw>>6)*n for raw,n in counts.items())
    squares=sum((raw>>6)**2*n for raw,n in counts.items())
    # Unbounded integer arithmetic, unlike the shifted Swift accumulator.
    return dict(column=column,minCode=min(counts)>>6,maxCode=max(counts)>>6,
                atMinRail=counts[-512*64],atMaxRail=counts[511*64],
                sum=total,sumOfSquares=squares,mean=total/groups,
                acRMS=math.sqrt(groups*squares-total**2)/groups,
                rms=math.sqrt(squares/groups))


def add_block(hist,raw):
    require(len(raw)==STEP,'wrong block size')
    block=array('h',raw)
    if sys.byteorder!='little':
        block.byteswap()
    for i in range(4):
        hist[i].update(block[i::4])


def levels(hist,card,identity,origin,checksum,version,number,divider,n,early):
    return dict(card=card,registryID=identity,origin=origin,frameSHA256=checksum,probeVersion=version,
                round=number,divisor=divider,groups=n,stoppedEarly=early,
                encoding='signed10',physicalChannelsVerified=False,voltageVerified=False,
                timebaseVerified=False,lanes=[channel(i,c,n) for i,c in enumerate(hist)])


def measurement(path,fixture=False):
    hist=[Counter() for _ in range(4)]
    r,state,info=inspect(path,fixture,retained_block=lambda raw:add_block(hist,raw))
    level=levels(hist,r['card'],r['registryID'],r['origin'],r['sha256'],r['probeVersion'],
                 state.get('RingRound',1),state['StreamDivisor'],info['groups'],info['stoppedEarly'])
    return level,r,state,info


def duo_measurement(path,fixture=False):
    hist=[[Counter() for _ in range(4)] for _ in range(2)]
    pair=verify_duo(path,fixture=fixture,retained_block=lambda i,raw:add_block(hist[i],raw))
    index=pair['index']
    cards=[]
    for i,card in enumerate('AB'):
        state=pair['cards'][card]['fields']
        number=index.get('continuation',{}).get('round',1)
        require(state['RingRound']==number and state['StreamDivisor']==index['divisor'],'duo settings')
        cards.append(levels(hist[i],card,index['registryIDs'][i],index['origin'],index['frameSHA256'][i],
                            index['probeVersion'],number,index['divisor'],index['groupsPerCard'],index['stoppedEarly']))
    return dict(index=index,manifestSHA256=pair['manifestSHA256'],cards=cards,codeCount=pair['codeCount'])


def predicted(data,preset,active,center):
    """Predict a change in observed code from the two actual DAC settings."""
    i=active
    mv=preset.get('rangesMV',[preset['rangeMV']]*2)[i]
    require('coupling' not in preset and 'coupling' not in center,'response needs DC')
    require(preset.get('impedanceOhms')==center.get('impedanceOhms')
            and preset.get('bandwidthMHz')==center.get('bandwidthMHz'),'changed signal path')
    band=preset.get('bandwidthMHz',preset.get('bandsMHz',[preset['filterMHz']]*2))[i]
    ohms=preset.get('impedanceOhms',[HIGH_Z,HIGH_Z])[i]
    require(ohms in (50,HIGH_Z) and (ohms!=50 or mv<5000),'invalid response path')
    rows,controls=positions()
    k=(114,tuple(sorted({0xb0:2*i,0x40:float(ohms),0x58:mv/1000}.items())))
    slope=struct.unpack_from('<f',data,controls[k])[0]
    span=struct.unpack_from('<f',data,rows[Key(12,i,4,ohms,DC,band,mv)])[0]
    require(math.isfinite(slope) and math.isfinite(span) and slope>0 and span>0,'invalid response table')
    return 1024*(preset['offsets'][i]-center['offsets'][i])/(slope*span)


def response(levels,deltas):
    require(len(levels)==4 and len(deltas)==2 and all(math.isfinite(x) and 32<=abs(x)<=190 for x in deltas),
            'insufficient or excessive stimulus')
    require(all(len(row['lanes'])==4 and [a['column'] for a in row['lanes']]==list(range(4)) for row in levels),
            'wrong columns')
    out=[]
    for i in range(4):
        observations=[row['lanes'][i] for row in levels]
        a,b,c,d=[lane['mean'] for lane in observations]
        rail_hits=sum(lane['atMinRail']+lane['atMaxRail'] for lane in observations)
        base=(a+d)/2
        diff=[b-base,c-base]
        match=[]
        for j,expected in enumerate(deltas):
            if (rail_hits==0 and abs(d-a)<=3 and abs(diff[j]-expected)<=max(4,.12*abs(expected))
                    and abs(diff[1-j])<=3):
                match.append(j)
        out.append(dict(column=i,deltaCodes=diff,baselineDriftCodes=d-a,railHits=rail_hits,
                        internalInput=match[0] if len(match)==1 else None))
    valid=Counter(lane['internalInput'] for lane in out)=={0:2,1:2}
    return dict(consistent=valid,lanes=out,predictedDeltaCodes=deltas,physicalChannelsVerified=False,
                voltageVerified=False,sampleOrderVerified=False)


def response_block(seconds,version,number):
    """Offset of the four runs containing this ordinal, after inspect()."""
    require(type(number) is int and 1<=number<=16,'invalid response round')
    if version>=228 and seconds in (1,2,12,8,60,16,120,40,300):
        return ((number-1)//4)*4
    return {9:4,15:8}.get(seconds,0)


def response_blocks(seconds,version):
    """A session checks continuity across rates before any group is compared."""
    if len(seconds)==16:
        require(version>=228 and seconds==[1]*4+[8]*4+[16]*4+[40]*4,'incomplete ordinary clock sweep')
        return (0,4,8,12)
    if len(seconds)==12:
        require(seconds==[6]*4+[9]*4+[15]*4,'incomplete clock sweep')
        return (0,4,8)
    require(len(seconds)==4 and len(set(seconds))==1 and seconds[0] not in (6,9,15),
            'expected four recordings of one profile or one complete sweep')
    return (0,)


def ordinary_clock(r,state):
    return (r['probeVersion']>=228 and state.get('RingSource')==4 and
            'pairedArm' not in r and 'sharedStart' not in r and
            not {'RingFrontStepTag','RingFrontEdgeTag','RingFrontGate'}.intersection(
                r.get('front',{}).get('fields',{})))


def compare(rows,data):
    require(len(rows)==4,'expected four runs')
    reference=rows[0][0]
    common=None
    seconds=rows[0][1]['seconds']
    start=response_block(seconds,reference['probeVersion'],reference['round'])
    prior=rows[0][2]['RingPrevious'] if start else 0
    settings=[]
    samples=[]
    for number,(level,report,state,info) in enumerate(rows,1):
        require(level['origin']=='directDMA' and level['round']==start+number and
                not level['stoppedEarly'] and level['probeVersion']>=125 and
                state['RingSource']==4 and state['RingPrevious']==prior and
                all(level[k]==reference[k] for k in ('card','registryID','probeVersion','groups','divisor')),
                'unrelated, partial or nonsequential recording')
        require(report['seconds']==seconds and reference['round']==start+1,'changed duration or starting round')
        if reference['probeVersion']>=228 and seconds in (1,2,12,8,60,16,120,40,300):
            require(ordinary_clock(report,state) and state.get('StreamClockSteps')==31 and
                    state.get('StreamClockRatio')==(0x02000000|reference['divisor']),
                    'missing ordinary two-input clock proof')
        prior=state['StreamStable']
        config=front_fields(report,pairs(report['summary'])[13][1],table=data)
        require('coupling' not in config,'response needs DC')
        require('impedanceOhms' not in config or level['probeVersion']>=174,
                'missing active/released termination evidence')
        key=(report['front']['binding'],config['tableSHA256'],config['rangeMV'],config['filterMHz'],
             config.get('rangesMV'),config.get('bandsMHz'),config.get('impedanceOhms'),config.get('bandwidthMHz'))
        require(common in (None,key),'mismatched binding, range or input path')
        common=key
        steps=config.get('positionSteps',[0,0])
        if number in (1,4):
            require(steps==[0,0],'missing baseline')
        else:
            i=number-2
            require(2<=abs(steps[i])<=4 and steps[1-i]==0,'one independent change per recording required')
        settings.append(config)
        samples.append(level)
    deltas=[predicted(data,settings[i+1],i,settings[0]) for i in range(2)]
    result=response(samples,deltas)
    if common[4] is not None:
        result.update(rangesMV=common[4],bandsMHz=common[5])
    if common[6] is not None:
        result.update(impedanceOhms=common[6],bandwidthMHz=common[7])
    result.update(card=reference['card'],tableSHA256=common[1],rangeMV=common[2],bandMHz=common[3],
                  divider=reference['divisor'],groups=reference['groups'],runs=samples,
                  offsets=[s['offsets'] for s in settings])
    return result


def audit(root,version):
    binding=verify_binding(root,version)
    rounds=len(binding['recordings'])
    require(rounds in (4,12,16),'expected four completed rounds or a full clock sweep')
    results={}
    for name in 'AB':
        raw=json.loads((root/f'v{version}-{name}-calibration.json').read_bytes())
        table=validate(raw,name,raw['registryID'],version)
        readings=[]
        for number,both in enumerate(binding['recordings'].values(),1):
            suffix='' if number==1 else '-'+str(number)
            row=measurement(content(root/f'v{version}-stream-front{suffix}',name+'.pxstream'))
            require(row[1]['registryID']==raw['registryID'] and row[1]['probeVersion']==version and
                    same(both[name],row[3]),'record changed after session verification')
            readings.append(row)
        blocks=response_blocks([r[1]['seconds'] for r in readings],version)
        groups=[compare(readings[i:i+4],table) for i in blocks]
        results[name]=groups if len(groups)>1 else groups[0]
    return results


def check_response(recorded, results):
    # Each Swift response describes one card at one rate.
    require(type(recorded) is dict and recorded.get('card') in ('A','B'), 'unknown response card')
    available=results[recorded['card']]
    candidates=available if isinstance(available,list) else [available]
    require(sum(same(recorded, r) for r in candidates)==1, 'different or ambiguous input response')


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('path',type=Path)
    parser.add_argument('--session',type=int,help='verify both cards and four conditioned rounds or a complete twelve- or sixteen-round clock sweep')
    parser.add_argument('--report',type=Path,help='compare to PXIeHost stream-codes, duo-codes, or stream-response (--session)')
    args=parser.parse_args()
    if args.session is not None:
        result=audit(args.path,args.session)
        if args.report:
            require(args.report.stat().st_size<=131072,'oversized comparison report')
            recorded=json.loads(args.report.read_bytes())
            check_response(recorded,result)
    else:
        result=duo_measurement(args.path) if args.path.suffix==".pxduo" else measurement(args.path)[0]
        if args.report:
            require(same(json.loads(args.report.read_bytes()),result),'different ADC statistics')
    print(json.dumps(result,indent=2,sort_keys=True,allow_nan=False))


if __name__=='__main__':
    try:
        main()
    except (ValueError,OSError,IndexError,KeyError,TypeError,OverflowError,struct.error) as exc:
        sys.exit('Invalid stream: '+str(exc))
