"""Rehash damaged conditioned headers and verify raw CSV and table identities."""
from copy import deepcopy
from hashlib import sha256
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_ring import match_front, HEADER, FRAME, inspect, front_fields, pairs
from tools.verify_manual import centers
from tools.verify_calibration import validate
from tools.verify_front_stream import content
from tools.verify_stream_codes import measurement, same


def reject_record(path,header,body,cli):
    # Recompute both hashes so a rejection has to reach the structural checks.
    obj=dict(header,sha256=sha256(body).hexdigest())
    payload=json.dumps(obj,sort_keys=True,separators=(',',':')).encode()
    encoded=b'SD200R01'+len(payload).to_bytes(8,'little')+sha256(payload).digest()+payload
    assert len(encoded)<=HEADER
    path.write_bytes(encoded.ljust(HEADER,b'\0')+body)
    try:
        inspect(path,True)
    except ValueError:
        pass
    else:
        raise AssertionError('Python accepted changed stream')
    if cli:
        result=subprocess.run([cli,'stream-info',path],capture_output=True,timeout=15)
        assert result.returncode==1,(obj,result.stderr[-300:])


def test_tables(report):
    directory=Path('build/verified-v105')
    if not directory.is_dir():
        return 0
    count=0
    for name in 'AB':
        raw=json.loads((directory/f'v105-{name}-calibration.json').read_bytes())
        data=validate(raw,name,raw['registryID'],105)
        for mv in (50,100,200,500,1000,2000,5000,10000,20000,50000):
            for slot,band in enumerate((20,175,300)):
                for a in range(-4,5):
                    for b in range(-4,5):
                        steps=(a,b)
                        offsets,caps,n,total=centers(data,mv,band,steps)
                        r=deepcopy(report)
                        tag=0 if steps==(0,0) else 128+(a+4)*9+b+4
                        r['summary'][10]=(tag<<16)|0x400
                        f=r['front']
                        f['tableSHA256']=raw['sha256']
                        r['control'][3]=300000
                        wait=(total-30500)//2
                        corrections=dict(Key={20000:0x3001,50000:0x3002}.get(mv,mv)+slot*16384+(tag<<16),Commands=n,Writes=2*n+4,AtArm=n+4,
                                         ReadyPolls=2*n,WaitUS=total,SetupUS=20500+wait,ReleaseUS=10000+wait,
                                         Offset0=offsets[0],Offset1=offsets[1],Cap0=caps[0],Cap1=caps[1])
                        f['fields'].update({'RingFront'+k:v for k,v in corrections.items()})
                        final=pairs(r['summary'])[13][1]
                        proof=front_fields(r,final,table=data)
                        assert proof==front_fields(r,final) and proof['filterMHz']==band and proof['rangeMV']==mv
                        assert proof.get('positionSteps',[0,0])==list(steps)
                        assert proof.get('requestedOffsetMV',[0,0])==[a*mv/32,b*mv/32]
                        for key in ('Cap0','Cap1','Offset0','Offset1','tableSHA256'):
                            wrong=deepcopy(r)
                            if key=='tableSHA256':
                                wrong['front'][key]='c'*64
                            else:
                                wrong['front']['fields']['RingFront'+key]^=1
                            try:
                                front_fields(wrong,final,table=data)
                            except ValueError:
                                pass
                            else:
                                raise AssertionError(key)
                        count+=1
    return count


def check_ordinary(folder,cli):
    # Independent list. Three returns at 4 s catch a previous ratio or flag
    # retained across frames, even if the affected duration is valid alone.
    durations=(1,4,2,12,8,60,4,16,120,40,300,4)
    dividers=(500,1250,500,500,2500,2500,1250,5000,5000,12500,12500,1250)
    changed=previous=0
    with TemporaryDirectory(dir=folder) as temporary:
        altered=Path(temporary)/'A.pxstream'
        for i,(seconds,div) in enumerate(zip(durations,dividers),1):
            path=folder/f'changes-{i}/A.pxstream'
            r,p,info=inspect(path,True)
            switched=div!=1250
            ratio=(0x02000000 if switched else 0)|div
            assert r['seconds']==seconds and r['probeVersion']>=228 and info['stoppedEarly']
            assert p['RingRound']==p['RingClosed']==i and p['RingPrevious']==previous
            assert p['RingSource']==4 and p['StreamDivisor']==div
            assert p['StreamClockRatio']==ratio and p['StreamClockSteps']==31*switched
            assert pairs(r['trace'])[11:14]==([(31,ratio),(0xe801e848,0x6801e848),
                    (0x32000000|div,0x0a000000|div)] if switched else [(0,0)]*3)
            previous=p['StreamStable']
            body=path.read_bytes()[HEADER:]
            for key,index,bit in [('control',12,57),('control',2,33),('trace',11,0),
                                  ('trace',11,57),('trace',12,31),('trace',12,62),
                                  ('trace',13,19),('trace',13,61),('summary',3,0)]:
                bad=deepcopy(r)
                bad[key][index]^=1<<bit
                reject_record(altered,bad,body,cli)
                changed+=1
            if switched:
                reject_record(altered,dict(r,probeVersion=227),body,cli)
                stripped=deepcopy(r)
                stripped['control'][2]-=2<<32
                stripped['control'][12]^=1<<57
                stripped['trace'][11:14]=[0]*3
                reject_record(altered,stripped,body,cli)
                changed+=2
    print('Ordinary clocks, 12 front-end archives and',changed,'damaged clock proofs rejected')


def main():
    folder=Path(sys.argv[1])
    cli=Path(sys.argv[2]) if len(sys.argv)>2 else None
    count=0
    for seconds,spans,filters,bands,offsets in [(4,[50000,2000],[20,300],[20,500],[-4687.5,250]),
                                               (16,[50,5000],[300,175],[500,175],[3.125,0])]:
        source=folder/f'split-{seconds}/A.pxstream'
        record,fields,details=inspect(source,True)
        config=details['front']
        assert config['rangesMV']==spans and config['bandsMHz']==filters
        assert config['bandwidthMHz']==bands and config['requestedOffsetMV']==offsets
        row=dict(ProbeVersion=record['probeVersion'],AnalogSweep=fields['RingFrontKey']&65535,
                 AnalogRange0MV=spans[0],AnalogRange1MV=spans[1],
                 AnalogBandwidth0MHz=filters[0],AnalogBandwidth1MHz=filters[1])
        match_front(config,row)
        for field in list(row)+['AnalogRangeMV','AnalogBandwidthMHz']:
            bad={**row,field:149 if field=='ProbeVersion' else row.get(field,0)+1}
            try:
                match_front(config,bad)
            except ValueError:
                count+=1
            else:
                raise AssertionError((field,seconds))
        for mode in ('old','pair','load','latch','span'):
            bad=deepcopy(record)
            target=bad['front']['fields']
            if mode=='old':
                bad['probeVersion']=149
            elif mode=='pair':
                target['RingFrontKey']=(fields['RingFrontKey']&~65535)|0xd000
            elif mode=='load':
                target['RingFrontKey']^=1<<26
                bad['summary'][10]^=1<<26
            elif mode=='latch':
                target['RingFrontAtArm']^=1<<20
            else:
                target['RingFrontWaitUS']+=100
            try:
                front_fields(bad,pairs(bad['summary'])[13][1])
            except ValueError:
                count+=1
            else:
                raise AssertionError((mode,seconds))
        if cli:
            assert json.loads(subprocess.check_output([cli,'stream-info',source]))==record
            with TemporaryDirectory(dir=folder) as output:
                target=Path(output)/'csv'
                index=json.loads(subprocess.check_output([cli,'lanes-export',source,target]))
                assert len(index['parts'])==1 and index['streamFront']==record['front']
                data=(target/index['parts'][0]['file']).read_bytes()
                assert len(data.splitlines())==7681 and sha256(data).hexdigest()==index['parts'][0]['csvSHA256']
    for term,d,mask,mv,bands in [(1,16,1,1000,[500,300]),(2,4,3,50,[20,20]),(3,16,0,5000,[500,500])]:
        source=folder/f'load{term}-{d}/A.pxstream'
        record,fields,details=inspect(source,True)
        assert fields['RingFrontTermination']==0x0c030c03^term
        if cli:
            assert json.loads(subprocess.check_output([cli,'stream-info',source]))==record
        with TemporaryDirectory(dir=folder) as temp:
            dest=Path(temp)/'mismatch.pxstream'
            raw=source.read_bytes()[HEADER:]
            for mode in ('missing','arming','released','start','final','first','last','latched'):
                r=deepcopy(record)
                f=r['front']['fields']
                body=bytearray(raw)
                if mode=='missing':
                    del f['RingFrontTermination']
                elif mode=='arming':
                    f['RingFrontTermination']^=1
                elif mode=='released':
                    f['RingFrontTermination']^=2<<16
                elif mode=='start':
                    r['summary'][8]^=1<<32
                elif mode=='final':
                    r['summary'][15]^=1<<32
                    r['control'][12]^=1
                else:
                    assert len(body)==2*FRAME
                    for frame in {'first':[0],'last':[1],'latched':[0,1]}[mode]:
                        body[frame*FRAME+36]^=term
                reject_record(dest,r,body,cli)
                count+=1
        config=details['front']
        assert config['bandwidthMHz']==bands and config['rangeMV']==mv
        assert config['impedanceOhms']==[50 if term&(1<<i) else 1000000 for i in range(2)]
        assert fields['RingFrontKey']>>24==(term<<2)+mask
        assert fields['RingFrontAtArm']>>28==8+term
        final=pairs(record['summary'])[13][1]
        for mode in ('old','paired','early-version','arm-duration','early-setup','early-release','wait','load','tag','witness'):
            bad=deepcopy(record)
            target=bad['front']['fields']
            if mode=='old':
                bad['probeVersion']=140
            elif mode=='paired':
                bad['pairedArm']=0
            elif mode=='early-version':
                bad['probeVersion']=145
                bad['pairedArm']=dict(beginUS=42,endUS=43)
            elif mode=='arm-duration':
                bad['pairedArm']=dict(beginUS=42,endUS=8042)
            elif mode=='early-setup':
                target['RingFrontSetupUS']=20500
            elif mode=='early-release':
                target['RingFrontReleaseUS']=10000
            elif mode=='wait':
                target['RingFrontWaitUS']+=600
            elif mode=='tag':
                bad['summary'][10]^=1<<26
            elif mode=='witness':
                target['RingFrontAtArm']^=1<<31
            else:
                target['RingFrontKey']^=1<<27
                bad['summary'][10]^=1<<27
            try:
                front_fields(bad,final)
            except ValueError:
                count+=1
            else:
                raise AssertionError((term,mode))
    for mask,d,steps in [(1,4,[-4,3]),(2,16,[2,-1]),(3,4,[0,0])]:
        source=folder/f'ac{mask}-{d}/A.pxstream'
        record,fields,details=inspect(source,True)
        assert details['front']['positionSteps']==steps
        assert details['front']['coupling']==['AC' if mask&(1<<i) else 'DC' for i in (0,1)]
        assert fields['RingFrontKey']>>24==mask
        assert fields['RingFrontAtArm']>>16==(0x1880,0x1022,0x1000)[mask-1]
        for flip in (1<<16,1<<28):
            bad=deepcopy(record)
            bad['front']['fields']['RingFrontAtArm']^=flip
            try:
                front_fields(bad,pairs(bad['summary'])[13][1])
            except ValueError:
                pass
            else:
                raise AssertionError('accepted changed coupling evidence')
            count+=1
    for d,mv,band,divider,steps in [(4,10000,20,1250,None),(16,1000,300,5000,None),
                                     (4,10000,20,1250,[-4,3]),(16,1000,300,5000,[2,-1])]:
        mode='held' if steps else 'conditioned'
        source=folder/f'{mode}-{d}/A.pxstream'
        record,fields,details=inspect(source,True)
        stats,*decoded=measurement(source,True)
        assert decoded==[record,fields,details]
        assert stats['groups']==7680 and stats['stoppedEarly'] and len(stats['lanes'])==4
        assert fields['StreamDivisor']==divider and details['groups']==7680
        assert details['front']['rangeMV']==mv and details['front']['filterMHz']==band
        assert details['front'].get('positionSteps')==steps
        assert fields['RingSource']==4 and fields['StreamPrior']==0
        with TemporaryDirectory(dir=folder) as t:
            out=Path(t)
            changed=out/'changed.pxstream'
            body=source.read_bytes()[HEADER:]
            if cli:
                cli_info=json.loads(subprocess.check_output([cli,'stream-info',source]))
                assert cli_info==record
                assert same(json.loads(subprocess.check_output([cli,'stream-codes',source])),stats)
                index=json.loads(subprocess.check_output([cli,'lanes-export',source,out/'csv']))
                assert index['streamFront']==record['front'] and 'analogTrigger' not in index
                assert index['sourceKind']=='fixture' and not index['calibrated']
                assert len(index['parts'])==1
                part=index['parts'][0]
                csv=(out/'csv'/part['file']).read_bytes()
                assert len(csv.splitlines())==7681 and part['csvSHA256']==sha256(csv).hexdigest()
                rows=[[int(v) for v in line.split(b',')[-4:]] for line in csv.splitlines()[1:]]
                for i,values in enumerate(zip(*rows)):
                    lane=stats['lanes'][i]
                    assert (min(values),max(values),sum(values),sum(v*v for v in values))==(
                        lane['minCode'],lane['maxCode'],lane['sum'],lane['sumOfSquares'])
            def negative(header):
                nonlocal count
                reject_record(changed,header,body,cli)
                count+=1
            # The per-operation read cap still includes 60 non-poll reads.
            if record['front']['fields']['RingFrontCommands']==20:
                assert record['front']['fields']['RingFrontReadyPolls']==276
            for n in (257,276,3012):
                r=deepcopy(record)
                r['front']['fields']['RingFrontReadyPolls']=n
                front_fields(r,pairs(r['summary'])[13][1])
                negative(dict(r,probeVersion=127))
            r['front']['fields']['RingFrontReadyPolls']=3013
            negative(r)
            for key in record['front']['fields']:
                for value in (None,-1,1<<50):
                    r=deepcopy(record)
                    f=r['front']['fields']
                    if value is None:
                        del f[key]
                    else:
                        f[key]=value
                    negative(r)
            for key,value in [('binding',0),('binding',True),('tableSHA256','C'*64),
                              ('tableSHA256','1'*63),('new',0)]:
                r=deepcopy(record)
                r['front'][key]=value
                negative(r)
            negative(dict(record,probeVersion=117))
            if steps:
                negative(dict(record,probeVersion=124))
            for tag in (1,127,168,209,65535):
                r=deepcopy(record)
                f=r['front']['fields']
                f['RingFrontKey']=(f['RingFrontKey']&0xffff)|(tag<<16)
                r['summary'][10]=(tag<<16)|0x400
                negative(r)
            for tag in (128,208):
                for i in range(2):
                    r=deepcopy(record)
                    f=r['front']['fields']
                    if i:
                        f['RingFrontKey']=(f['RingFrontKey']&0xffff)|(tag<<16)
                    else:
                        r['summary'][10]=(tag<<16)|0x400
                    negative(r)
            negative(dict(record,front=None))
            negative(dict(record,front=[]))
            negative(dict(record,front=dict(record['front'],fields=None)))
            negative(dict(record,front=dict(record['front'],fields=[])))
            for key,n,value in [('summary',10,0),('summary',10,0x300),('trace',15,2),('control',3,90000)]:
                r=deepcopy(record)
                r[key][n]=value
                negative(r)
            r=deepcopy(record)
            del r['front']
            negative(r)
            link=out/'untrusted.pxstream'
            link.symlink_to(source.resolve())
            try:
                content(out,link.name)
            except ValueError:
                pass
            else:
                raise AssertionError('accepted linked recording')
    check_ordinary(folder,cli)
    matched=test_tables(record)
    print('Conditioned streams: twelve models,',count,'broken headers rejected,',matched,'archived DC settings checked')


if __name__=='__main__':
    main()
