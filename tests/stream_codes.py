"""Offline, deterministic rail and disconnected response checks."""
from collections import Counter
from copy import deepcopy
import math
from pathlib import Path
import sys

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_stream_codes import (channel,measurement,check_response,response,compare,predicted,validate,
                                       content,json,same)
from tools.verify_manual import centers, held_latch


def rejected(call):
    try:
        call()
    except ValueError:
        return
    raise AssertionError('unexpected validation success')


def model():
    # Full-size, almost constant negative input. A floating sum of raw
    # second moments would lose precision for this single-code departure.
    n=42005760
    for q in (-512,-511,-1,0,1,510):
        c=Counter({q*64:n-1,(q+1)*64:1})
        r=channel(0,c,n)
        assert r['mean']==q+1/n and r['acRMS']==math.sqrt(n-1)/n
        assert r['atMinRail']==(n-1 if q==-512 else 0) and r['atMaxRail']==(q==510)
    for q in (-32769,-32767,-1,1,63,32768):
        rejected(lambda:channel(0,Counter({q:1}),1))
    data=[]
    for i in range(4):
        row=[]
        for column,source in enumerate((1,0,0,1)):
            x=column-7+([87,-83][source] if i==source+1 else 0)
            row.append(channel(column,Counter({x*64:10}),10))
        data.append(dict(lanes=row))
    result=response(data,[88,-83])
    assert result['consistent'] and [x['internalInput'] for x in result['lanes']]==[1,0,0,1]
    for i in range(4):
        for j in range(4):
            broken=deepcopy(data)
            broken[i]['lanes'][j]['mean']+=45
            assert not response(broken,[88,-83])['consistent']
            for field in ('atMinRail','atMaxRail'):
                broken=deepcopy(data)
                broken[i]['lanes'][j][field]=1
                assert not response(broken,[88,-83])['consistent']
    assert not response(data,[-88,83])['consistent']
    assert not response([data[0],data[2],data[1],data[3]],[88,-83])['consistent']
    rejected(lambda:response(data,[88,float('nan')]))
    rejected(lambda:response(data[:3],[88,-83]))
    return data


def proof(folder,data):
    archive=Path('build/verified-v105')
    if not archive.is_dir():
        return 0
    row=measurement(folder/'conditioned-4'/'A.pxstream',True)
    rows=[]
    # Only compare() receives these synthetic summaries. The on-disk
    # captures remain fixtures and cannot pass verify_binding().
    count=0
    for name in 'AB':
        raw=json.loads(content(archive,f'v105-{name}-calibration.json').read_bytes())
        table=validate(raw,name,raw['registryID'],105)
        for span in (50,100,200,500,1000,2000,5000,10000,20000,50000):
            for slot,band,term in ((i,b,t) for i,b in enumerate((20,175,300))
                                  for t in (range(4) if span<5000 else [0])):
                loads=bin(term).count('1')
                presets=[]
                rows=[]
                for j,steps in enumerate(((0,0),(-3,0),(0,3),(0,0))):
                    level,r,state,info=deepcopy(row)
                    level.update(deepcopy(data[j]),origin='directDMA',round=j+1,stoppedEarly=False)
                    state.update(RingPrevious=state['StreamStable'] if j else 0)
                    a,b=steps
                    tag=128+9*(a+4)+b+4 if a or b else 0
                    tag+=term<<10
                    r['summary'][10]=(tag<<16)|0x400|j
                    r['control'][3]=300000
                    r['front']['tableSHA256']=raw['sha256']
                    offsets,caps,n,total=centers(table,span,band,steps,term=term)
                    cfg=dict(rangeMV=span,filterMHz=band,offsets=offsets)
                    if term:
                        cfg.update(impedanceOhms=[50 if term>>i&1 else 1000000 for i in range(2)],
                                   bandwidthMHz=[500 if (term>>i&1 and band==300) else band for i in range(2)])
                        r['front']['fields']['RingFrontTermination']=0x0c030c03^term
                    presets.append(cfg)
                    wait=(total-30500)//2
                    fields=dict(Key={20000:0x3001,50000:0x3002}.get(span,span)+slot*16384+(tag<<16),Commands=n,Writes=2*n+4+2*loads,
                                AtArm=(held_latch(span,0,term)<<16)+n+4+loads,ReadyPolls=2*n,WaitUS=total,SetupUS=20500+wait,ReleaseUS=10000+wait,
                                Offset0=offsets[0],Offset1=offsets[1],Cap0=caps[0],Cap1=caps[1])
                    r['front']['fields'].update({'RingFront'+k:v for k,v in fields.items()})
                    rows.append((level,r,state,info))
                deltas=[predicted(table,presets[i+1],i,presets[0]) for i in range(2)]
                assert deltas[0]>0>deltas[1]
                for k,j in enumerate((1,0,0,1)):
                    rows[j+1][0]['lanes'][k]['mean']=k-7+round(deltas[j])
                result=compare(rows,table)
                assert result['consistent']
                if span==10000 and band==20:
                    groups=[]
                    for rate,(seconds,divider) in enumerate(((6,2500),(9,5000),(15,12500))):
                        series=deepcopy(rows)
                        for i,(record,report,state,_) in enumerate(series):
                            report['seconds']=seconds
                            record.update(card=name,divisor=divider,round=4*rate+i+1)
                            if rate and not i:
                                state['RingPrevious']=state['StreamStable']
                        response=compare(series,table)
                        assert response['consistent'] and response['divider']==divider
                        groups.append(response)
                        broken=deepcopy(series)
                        broken[2][0]['round']+=4
                        rejected(lambda:compare(broken,table))
                    for value in groups:
                        check_response(value,{name:value})
                        check_response(value,{name:groups})
                        rejected(lambda:check_response(value,{name:groups+[value]}))
                        rejected(lambda:check_response(dict(value,divider=1250),{name:groups}))
                        rejected(lambda:check_response(dict(value,card='?'),{name:groups}))
                if term:
                    assert result['impedanceOhms']==cfg['impedanceOhms']
                    assert result['bandwidthMHz']==cfg['bandwidthMHz']
                    changed=deepcopy(rows)
                    changed[0][1]['front']['fields']['RingFrontTermination']^=1
                    rejected(lambda:compare(changed,table))
                    changed=deepcopy(rows)
                    for record,report,_,_ in changed:
                        record['probeVersion']=report['probeVersion']=173
                        del report['front']['fields']['RingFrontTermination']
                    rejected(lambda:compare(changed,table))
                    rejected(lambda:predicted(table,dict(cfg,coupling=['AC','DC']),0,cfg))
                    rejected(lambda:predicted(table,dict(cfg,impedanceOhms=[1000000]*2),0,cfg))
                count+=1
                for index,key,value in ((0,'round',3),(0,'groups',1),(0,'probeVersion',124),
                                        (0,'origin','fixture'),(0,'divisor',5000),(0,'stoppedEarly',True),
                                        (0,'registryID','0x444'),(2,'RingPrevious',1),(2,'RingSource',0)):
                    broken=deepcopy(rows)
                    broken[1][index][key]=value
                    rejected(lambda:compare(broken,table))
                for k in ('binding','tableSHA256'):
                    broken=deepcopy(rows)
                    broken[2][1]['front'][k]=23 if k=='binding' else 'c'*64
                    rejected(lambda:compare(broken,table))
                for i in (1,2,3):
                    broken=deepcopy(rows)
                    broken[i][1]['front']['fields']['RingFrontOffset0']^=1
                    rejected(lambda:compare(broken,table))
                rejected(lambda:compare(rows[:-1],table))
    return count


if __name__=='__main__':
    models=model()
    n=proof(Path(sys.argv[1]),models)
    print('Retained code statistics, single-code changes, lane permutations and',n,'two-input span/filter cases checked')
