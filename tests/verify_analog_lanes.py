"""Verify signed-10 CSVs by rebuilding the original, unscaled DMA words."""
import argparse
from array import array
from math import isclose
from base64 import b64decode
from hashlib import sha256
import json
from pathlib import Path
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.collect_desk import decode,header
from tools.verify_edge_record import verify_capture
from tools.verify_full_analog import HEADER, PRE, TOTAL, load
from tools.verify_analog import coefficients,trial_band,full_width_mv
from tools.verify_calibration import validate
from tools import verify_burst


def step_scale(file,card,version,trigger):
    if file.suffix=='.pxburst':
        with file.open('rb') as handle:
            source=verify_burst.centered_header(handle,verify_burst.MAGIC)[0]
    elif file.suffix=='.pxfast':
        source=header(file.read_bytes())['source']
    else:
        source=decode(file.read_bytes())
    table=source['table']
    data=validate(table,card,table['registryID'],version)
    result=coefficients(data,trigger['input'],trigger['rising'],version=version,
                        level_mv=trigger['levelMV'],range_mv=trigger.get('requestedRangeMV',1000),
                        band=trigger['requestedBandwidthMHz'],
                        step_scale=True,width_mv=full_width_mv(version,trigger.get('requestedRangeMV',1000))
                        if file.suffix in ('.pxfast','.pxburst') or (file.suffix=='.pxedge' and version>=249) else 0)
    return result, source.get('round')


def check_scale(actual,predicted,steps):
    def near(a,b):
        assert type(a) in (int,float) and isclose(a,b,rel_tol=0,abs_tol=1e-8), (a,b)
    assert set(actual)==set(predicted)
    for k,v in predicted.items():
        if k=='tableSHA256' or k.endswith('DAC'):
            assert actual[k]==v and type(actual[k]) is type(v)
        else:
            near(actual[k],v)
    for row in steps:
        near(row['equivalentMV'],row['deltaCodes']*predicted['mvPerCode'])
        near(row['residualCodes'],row['deltaCodes']-predicted['predictedMV']/predicted['mvPerCode'])


def expected(file,fixture):
    if file.suffix=='.pxedge':
        item=decode(file.read_bytes())
        c=item['table']
        version=c['version']
        card=c['card']
        check,_=verify_capture(item,card,c['registryID'],version,'fixture' if fixture else 'driverCache')
        def slot(packet,w):
            start=w['firstGroup']
            skip=8*(start%16)
            origin=b64decode(packet['payload'],validate=True)[skip:skip+8*2048]
            return start,2048,start+1024,sha256(origin).hexdigest()
        records=[slot(p,w) for p,w in zip(item['waves'],check['windows'])]
        divisor=1250
        kind='edge'
    elif file.suffix=='.pxburst':
        assert not fixture
        info={}
        with file.open('rb') as handle:
            report=verify_burst.read_file(handle,context=info)
        card,version=info['name'],info['version']
        records=[(start,TOTAL//8,start+PRE,digest)
                 for start,digest in zip(info['first'],report['summary']['dataSHA256'])]
        check=dict(channel=report['comparatorInput'],rising=report['rising'],levelMV=report['levelMV'],
                   filterMHz=info['front']['filterMHz'],rangeMV=info['front']['rangeMV'])
        divisor=1
        kind='comparatorBurst'
    else:
        assert file.suffix=='.pxfast'
        with file.open('rb') as handle:
            summary,card,_,version,positions,check=load(handle.read(HEADER),fixture)
        records=[(start//8,TOTAL//8,start//8+PRE,digest)
                 for (start,_),digest in zip(positions,summary['dataSHA256'])]
        divisor=1
        kind='fast'
    trigger=dict(input=check['channel'],levelMV=check.get('levelMV',0),divisor=divisor,
                 rising=check['rising'],requestedBandwidthMHz=check.get('filterMHz',trial_band(version)))
    if version>=100:
        trigger['requestedRangeMV']=check['rangeMV']
    return kind+('Fixture' if fixture else ''),card,version,trigger,records


def check_width(item,x,short,rising,threshold,reference):
    width=4 if short else 16
    assert item['transitionBlockGroups']==width
    sign=1 if rising else -1
    n=256 if short else 4096
    begin=128 if short else 0
    end=1664 if short else len(x)-n
    a=sign*sum(x[begin:begin+n])/n
    b=sign*sum(x[end:end+n])/n
    assert b-a>=64 and item['deltaCodes']==sign*(b-a)
    band=max(3,(b-a)/20)
    y=[sign*sum(x[j:j+width])/width for j in range(0,len(x),width)]

    def position(level):
        # Independent reconstruction from the complete sequence of blocks.
        # The first high block must follow the last low block. Use the
        # final upward interpolation between these two stable states.
        lo=next((j for j in range(len(y)-1,-1,-1) if y[j]<=level-band),None)
        hi=next((j for j,v in enumerate(y) if v>=level+band),None)
        if lo is None or hi is None or lo>=hi:
            return None
        j=next(j for j in range(hi,lo,-1) if y[j-1]<level<=y[j])
        return (j-1+(level-y[j-1])/(y[j]-y[j-1]))*width+(width-1)/2

    if threshold is not None:
        target=sign*threshold
        crossing=position(target)
        if crossing is not None:
            crossing-=reference
            if short and (abs(crossing)>320 or a>target-band or b<target+band):
                crossing=None
        if crossing is None:
            assert 'thresholdMinusReference' not in item
        else:
            assert isclose(item['thresholdMinusReference'],crossing,rel_tol=0,abs_tol=1e-6)
    first,last=[position(a+f*(b-a)) for f in (.1,.9)]
    if first is None or last is None or last-first<width*2:
        assert 'transitionGroups' not in item
    else:
        assert isclose(item['transitionGroups'],last-first,abs_tol=1e-6,rel_tol=0)


def verify(file,folder,fixture=False,*,measurements=False):
    kind,card,version,trigger,records=expected(file,fixture)
    index=decode((folder/'index.json').read_bytes())
    assert (index['sourceKind'],index['version'],index['analogTrigger'])==(kind,version,trigger)
    assert not any(index[k] for k in ('calibrated','physicalChannelsVerified','timebaseVerified'))
    assert index['source']==file.name and index['sourceSHA256']==sha256(file.read_bytes()).hexdigest()
    assert len(records) in ((4,8,16) if kind=='comparatorBurst' and version>=239 else
                            (4,) if kind=='comparatorBurst' else (2,)) and index['encoding']=='signed10'
    entries=iter(index['parts'])
    short=trigger['divisor']==1250
    i=trigger['input']
    lanes=[i,i+2] if short else [2*i,2*i+1]
    detail=index.get('internalSteps')
    if measurements or detail is not None:
        assert len(detail)==2*len(records)
        assert [(d['label'],d['column']) for d in detail]==[(card+str(r+1),k) for r in range(len(records)) for k in lanes]
    threshold=None
    if measurements or version>=101 or 'offsetStepScale' in index:
        predicted,cycle=step_scale(file,card,version,trigger)
        assert json.dumps(index.get('captureRound'),sort_keys=True)==json.dumps(cycle,sort_keys=True)
        check_scale(index['offsetStepScale'],predicted,detail)
        threshold=predicted['activeCode']
    pack=struct.Struct('<4h').pack
    for number,(first,count,ref,digest) in enumerate(records,1):
        label=card+str(number)
        checksum=sha256()
        columns=[array('h'),array('h')]
        pos=first
        part=0
        while pos<first+count:
            part+=1
            item=next(entries)
            assert (item['label'],item['firstGroup'],item['referenceGroup'])==(label,pos,ref)
            assert item['file']==f'v{version}-{label}-{part:03d}.csv' and not item['internalPattern']
            path=folder/item['file']
            assert sha256(path.read_bytes()).hexdigest()==item['csvSHA256']
            with path.open('rb') as stream:
                assert next(stream)==b'sample,L0_signed10,L1_signed10,L2_signed10,L3_signed10\n'
                for line in stream:
                    n,a,b,c,d=map(int,line.split(b','))
                    assert n==pos
                    checksum.update(pack(a<<6,b<<6,c<<6,d<<6))
                    if detail:
                        values=(a,b,c,d)
                        columns[0].append(values[lanes[0]])
                        columns[1].append(values[lanes[1]])
                    pos+=1
            assert 0<item['groups']==pos-item['firstGroup']<=983040
        if detail:
            for j,col in enumerate(columns):
                check_width(detail[2*(number-1)+j],col,short,trigger['rising'],threshold,ref-first)
        assert part==(3 if count>2048 else 1)
        assert pos==first+count and checksum.hexdigest()==digest
    assert next(entries,None) is None
    return sum(r[1] for r in records)


def test(host,file,fixture):
    with TemporaryDirectory() as d:
        folder=Path(d)/'export'
        command=[host,'lanes-export',file,folder]
        result=subprocess.run(command,capture_output=True,check=True,timeout=180)
        index=decode((folder/'index.json').read_bytes())
        assert decode(result.stdout)==index
        reported=decode(subprocess.run([host,'step-audit',file],capture_output=True,check=True,timeout=120).stdout)
        assert reported==dict(index,parts=[])
        scale=reported['offsetStepScale']
        for key,value in scale.items():
            changed="1"*64 if key=='tableSHA256' else value+1
            try:
                check_scale(dict(scale,**{key:changed}),scale,reported['internalSteps'])
            except AssertionError:
                pass
            else:
                raise AssertionError('failed to reject changed scale '+key)
        assert subprocess.run(command,capture_output=True,timeout=60).returncode==1
        groups=verify(file,folder,fixture,measurements=True)
        invalid=Path(d)/('invalid'+file.suffix)
        invalid.write_bytes(file.read_bytes()[:-1])
        destination=Path(d)/'bad'
        assert subprocess.run([host,'lanes-export',invalid,destination],capture_output=True,timeout=60).returncode==1
        assert not destination.exists()
        for wrong in (invalid,folder/'index.json'):
            attempt=subprocess.run([host,'step-audit',wrong],capture_output=True,timeout=60)
            assert attempt.returncode==1 and not attempt.stdout
        return groups


if __name__=='__main__':
    if not __debug__:
        sys.exit('enable assertions')
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--fixture',action='store_true')
    p.add_argument('host',type=Path)
    p.add_argument('files',nargs='+',type=Path)
    a=p.parse_args()
    for src in a.files:
        print(src.name,test(a.host,src,a.fixture),'verified CSV groups',flush=True)
