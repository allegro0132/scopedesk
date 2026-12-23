"""Rebuild an SD200U01, SD200U02 or SD200U03 pair from the two streams without IOKit or Swift.

Time bounds refer to mach_continuous_time. The records use independent
sample origins. Neither PXI_Clk10 nor concurrent writers prove phase lock.
"""
import argparse
import os
import shutil
from uuid import UUID
from hashlib import sha256
import json
from pathlib import Path

if __package__:
    from .verify_ring import inspect, pairs, point, match_front, front_fields, FLOW_EDGES, FLOW_PROFILES, flow_limits, LIMITS, PERIOD_NS, HEADER, FRAME, check, require
else:
    from verify_ring import inspect, pairs, point, match_front, front_fields, FLOW_EDGES, FLOW_PROFILES, flow_limits, LIMITS, PERIOD_NS, HEADER, FRAME, check, require


def encoded(x):
    return json.dumps(x, sort_keys=True, separators=(',', ':'), allow_nan=False).encode()


def regular(p, size):
    require(p.is_file() and not p.is_symlink() and 0 < p.stat().st_size <= size, p.name+' invalid file')


MAX_MEMBER=HEADER+max(LIMITS.values())*FRAME


def logical_windows(seconds, count):
    require(type(seconds) is int and seconds in (4,8,10,16,20,30,40,45,60,120,150,180,300,900),
            'unsupported paired duration')
    require(type(count) is int and 1<=count<=LIMITS[seconds], 'invalid transfer count')
    if seconds not in FLOW_PROFILES:
        return count
    require(not any(edge<count<edge+4 for edge,_ in FLOW_EDGES), 'partial paired turn')
    return count-3*sum(count>=edge+4 for edge,_ in FLOW_EDGES)


def timing(arms, first, last, turns, seconds=8):
    require(len(turns)==2, 'expected two members')
    n=len(turns[0])
    logical_windows(seconds,n)
    deadline=flow_limits(seconds)[2]
    require(len(turns)==len(arms)==len(first)==len(last)==2 and 1<=n<=LIMITS[seconds] and n==len(turns[1]),
            'unequal transfer counts')
    require(max(t['endUS'] for t in arms)-min(t['beginUS'] for t in arms)<8000,
            'arm separation')
    begin,finish=[],[]
    for i,a in enumerate(arms):
        require(0<a['beginUS']<=a['endUS'] and
                a['endUS']-a['beginUS']<=first[i]<last[i]<deadline,
                'invalid active interval')
        begin.append(a['beginUS']+first[i])
        finish.append(a['beginUS']+last[i])
    start,end=max(begin),min(finish)
    require(start<end,'no writer overlap')
    prev=None
    gaps,holds=[],[]
    for j in range(n):
        for c in range(2):
            x,y=turns[c][j]
            require(start<=x<y<=finish[c],f'transfer outside active interval {c}/{j}')
            if prev is not None:
                require(prev<=x,f'concurrent or reversed transfer {c}/{j}')
                gaps.append(x-prev)
            holds.append(y-x)
            prev=y
    return dict(arms=arms,overlapUS=end-start,minIdleUS=min(gaps),maxTurnUS=max(holds),
                windowsPerCard=n,triggerShared=False,phaseVerified=False)


def verify(path, *, fixture=False, tables=None, retained_block=None, observe_frame=None):
    return verify_with_reports(path, fixture=fixture, tables=tables, retained_block=retained_block,
                               observe_frame=observe_frame)[0]


def verify_with_reports(path, *, fixture=False, tables=None, retained_block=None, observe_frame=None):
    path=Path(path)
    require(path.name=='AB.pxduo','manifest name')
    regular(path,4096)
    require(not any(os.path.lexists(path.parent/(n+'-no-start.json')) for n in ('A','B','AB')),
            'mixed waveform and expiry in one acquisition')
    manifest=path.read_bytes()
    reports,first,last,turns=[],[],[],[[],[]]
    details={}
    for i,name in enumerate('AB'):
        member=path.parent/(name+'.pxstream')
        regular(member,MAX_MEMBER)
        def add(raw,card=i):
            retained_block(card,raw)
        def observe_member(raw,card=i):
            observe_frame(card,raw)
        r,fields,stats=inspect(member,fixture,paired=True,turns=turns[i],
                               observe_frame=observe_member if observe_frame is not None else None,
                               retained_block=add if retained_block is not None else None)
        check(r,name,card=name)
        if tables is not None:
            require(len(tables)==2 and 'front' in r,'missing paired front end')
            front_fields(r,pairs(r['summary'])[13][1],table=tables[i])
        s=pairs(r['summary'])
        _,ceiling,deadline=flow_limits(r['seconds'])
        first.append(point([w for e in s[6:9] for w in e],deadline,ceiling)[1])
        last.append(point([w for e in s[13:] for w in e],deadline,ceiling)[0])
        reports.append(r)
        details[name]=dict(stats,fields=fields)
    a,b=reports
    require(a['seconds']==b['seconds'] and a['origin']==b['origin'] and
            a['probeVersion']==b['probeVersion'] and a['registryID']!=b['registryID'],
            'different protocol or repeated registry ID')
    bound=timing([r['pairedArm'] for r in reports],first,last,turns,a['seconds'])
    n=bound['windowsPerCard']
    groups=logical_windows(a['seconds'],n)*3840
    require(all(details[k]['groups']==groups and details[k]['retainedBytes']==groups*8 for k in 'AB'),
            'mismatched logical lengths')
    shared='sharedStart' in a
    require(shared==('sharedStart' in b),'only one board reports a shared start')
    analog='RingFrontGate' in a.get('front',{}).get('fields',{})
    require(analog==('RingFrontGate' in b.get('front',{}).get('fields',{})),'only one comparator record')
    if analog:
        if __package__:
            from .verify_launch import gated_order
        else:
            from verify_launch import gated_order
        bound.update(triggerShared=True,start=gated_order(reports))
    elif shared:
        if __package__:
            from .verify_launch import order
        else:
            from verify_launch import order
        gate=order(a['sharedStart']['words'],b['sharedStart']['words'])
        require(gate.pop('phaseVerified') is False,'unexpected phase claim')
        bound.update(triggerShared=True,start=dict(route='PXI_Trig0',source='A',pulses=1,**gate))
    index=dict(format='SD200U03' if analog else 'SD200U02' if shared else 'SD200U01',origin=a['origin'],probeVersion=a['probeVersion'],divisor=PERIOD_NS[a['seconds']]*5//4,
               groupsPerCard=groups,registryIDs=[r['registryID'] for r in reports],
               frameSHA256=[r['sha256'] for r in reports],
               reportSHA256=[sha256(encoded(r)).hexdigest() for r in reports],
               timing=bound,stoppedEarly=n<LIMITS[a['seconds']],referenceSource='PXI_Clk10',
               calibrated=False,timebaseVerified=False,physicalChannelsVerified=False)
    turn=details['A']['round']
    require(turn==details['B']['round'],'different A/B passes')
    if turn!=1:
        index['continuation']=dict(round=turn, previousStops=[details[k]['previousStop'] for k in 'AB'])
    if a['seconds']!=8:
        index.update(requestedSeconds=a['seconds'])
    if 'front' in a or 'front' in b:
        require('front' in a and 'front' in b and a['probeVersion']>=121 and
                a['front']['binding']!=b['front']['binding'],'mixed or duplicate front-end evidence')
        index.update(fronts=[a['front'],b['front']])
    require(encoded(index)==manifest,'manifest mismatch')
    return dict(index=index,manifestSHA256=sha256(manifest).hexdigest(),cards=details,
                codeCount=8*groups,retainedBytes=16*groups), reports


def no_start(path, *, fixture=False, tables=None):
    """A paired expiry may never substitute for a triggered recording or a solo expiry."""
    if __package__:
        from .verify_launch import gated_order
        from .verify_ring import inspect_no_start
    else:
        from verify_launch import gated_order
        from verify_ring import inspect_no_start
    path=Path(path)
    require(path.name=='AB-no-start.json' and (tables is None or len(tables)==2),'bad no-start publication')
    regular(path,131072)
    require(not any(os.path.lexists(path.parent/n) for n in ('AB.pxduo','A.pxstream','B.pxstream')),
            'expired acquisition has a waveform')
    reports,details=[],{}
    for i,card in enumerate('AB'):
        member=path.parent/(card+'-no-start.json')
        r,fields,stats=inspect_no_start(member,fixture,table=None if tables is None else tables[i],paired=True)
        require(r['card']==card,'expiry on wrong board')
        reports.append(r)
        details[card]=dict(stats,fields=fields)
    edge=gated_order(reports,expired=True)
    expected=dict(cards=reports,comparatorKey=edge['comparatorKey'],waveformBytes=0,phaseVerified=False)
    manifest=path.read_bytes()
    require(encoded(expected)==manifest,'expiry manifest mismatch')
    return dict(noStart=expected,manifestSHA256=sha256(manifest).hexdigest(),cards=details,
                codeCount=0,retainedBytes=0)


def receipt_path(receipt,version,local):
    quiet='noStart' in receipt
    leaf='AB-no-start.json' if quiet else 'AB.pxduo'
    token=receipt['sessionID']
    path=Path(receipt['file'])
    require(type(token) is str and str(UUID(token)).upper()==token and UUID(token).version==4,
            'duo session ID')
    require(path.is_absolute() and '..' not in path.parts and len(path.parts)>=7 and
            path.parts[-6:]==('Library','Application Support','ScopeDesk','SD200',token,leaf),
            'duo session path')
    if local:
        root=(Path.home()/'Library/Application Support/ScopeDesk/SD200').resolve(strict=True)
        require(path==root/token/leaf and not path.parent.is_symlink() and
                path.parent.stat().st_uid==os.getuid() and path.parent.stat().st_mode&0o077==0,
                'wrong private session directory')
    if quiet:
        expected=dict(applicationVersion=version,transport='inProcess',action='duo-front',card='AB',
                      sessionID=token,file=str(path),sections=[],pagesPerSection=0,noStart=receipt['noStart'])
        require(version>=213 and encoded(receipt)==encoded(expected),'incorrect duo no-start receipt')
        return path
    n=receipt['index']['timing']['windowsPerCard']
    seconds=receipt['index'].get('requestedSeconds',8)
    windows=logical_windows(seconds,n)
    require(receipt['index']['groupsPerCard']==windows*3840 and
            (seconds not in FLOW_PROFILES or version>=199),'invalid paired geometry')
    conditioned='fronts' in receipt['index']
    require(not conditioned or version>=121,'unsupported duo front end')
    resumed='continuation' in receipt['index']
    if resumed:
        turn=receipt['index']['continuation']['round']
        require(type(turn) is int and 2<=turn<=4 and conditioned and version>=279 and seconds==20 and
                not receipt['index']['timing']['triggerShared'],'invalid paired continuation')
    expected=dict(applicationVersion=version,transport='inProcess',
                  action='duo-next' if resumed else 'duo-front' if conditioned else 'duo',card='AB',
                  sessionID=token,file=str(path),sections=['A','B'],pagesPerSection=(windows+31)//32,
                  index=receipt['index'])
    require(encoded(receipt)==encoded(expected),'incorrect duo receipt')
    return path


def repeat_bit(version, fields, closed):
    """Read the release decision from the driver, never infer it from the sample count."""
    announced=(version>=280 and fields.get('RingDuo')==1 and fields.get('RingSource')==4 and
               fields.get('RingFrontKey')==1000 and fields.get('StreamDivisor')==6250 and
               fields.get('RingLimit')==1042 and 'RingFrontGate' not in fields and
               not any(k.startswith('RingStart') for k in fields))
    if not announced:
        require('RingDuoReady' not in closed,'unexpected rearm decision')
        return None
    value=closed.get('RingDuoReady')
    require(type(value) is int and value in (0,1) and
            (not value or (fields['StreamCompleted']==1042 and fields['RingEarly']==0 and
                           1<=fields['RingClosed']<4)), 'invalid rearm decision')
    return value


def inspect_folder(folder,p,receipt,*,fixture=False,previous=None):
    names={'bindings.json','before.json','after.json','first-closed.json','closed.json',
           'A-commit.json','B-commit.json'}
    quiet='noStart' in receipt
    names.update({'A-no-start.json','B-no-start.json','AB-no-start.json'} if quiet else
                 {'A.pxstream','B.pxstream','AB.pxduo'})
    turn=1 if quiet else receipt['index'].get('continuation',{}).get('round',1)
    require((turn==1)==(previous is None),'unexpected or missing previous recording')
    if turn>1:
        names.add('predecessor.json')
    conditioned=quiet or 'fronts' in receipt['index']
    if conditioned:
        names.update({'A-front.json','B-front.json'})
    require(folder.is_dir() and not folder.is_symlink() and {x.name for x in folder.iterdir()}==names,
            'unexpected, incomplete or missing member')
    def read(stem):
        path=folder/(stem+'.json')
        regular(path,1048576)
        data=path.read_bytes()
        record=json.loads(data)
        require(data==encoded(record),stem+' canonical form')
        return record
    tables=None
    if conditioned:
        if __package__:
            from .verify_calibration import validate
        else:
            from verify_calibration import validate
        tables=[validate(p.read(k+'-calibration'),k,p.ids[i],p.version) for i,k in enumerate('AB')]
    if quiet:
        result=no_start(folder/'AB-no-start.json',fixture=fixture,tables=tables)
        require(encoded(receipt['noStart'])==encoded(result['noStart']),'paired expiry does not match')
        reports=result['noStart']['cards']
        require([r['registryID'] for r in reports]==p.ids and all(r['probeVersion']==p.version for r in reports),
                'wrong stopped pair')
        fronts=[r['front'] for r in reports]
        n=0
    else:
        result=verify(folder/'AB.pxduo',fixture=fixture,tables=tables)
        index=result['index']
        check(index,'duo identity',registryIDs=p.ids,probeVersion=p.version)
        require(encoded(receipt['index'])==encoded(index),'receipt does not match the local pair')
        fronts=index.get('fronts')
        n=index['timing']['windowsPerCard']
    tokens=[p.log('prepared')['bindings'][c] for c in 'AB']
    require(encoded(read('bindings'))==encoded(tokens),'preparation binding mismatch')
    if previous is None:
        before=p.read('host-front-b' if conditioned else 'host-prepared')
    else:
        prior,before=previous
        stops=[prior['cards'][k]['stable'] for k in 'AB']
        expected=dict(round=turn-1,bindings=tokens,stops=stops,manifestSHA256=prior['manifestSHA256'])
        require(encoded(read('predecessor'))==encoded(expected) and prior['bindings']==tokens and
                prior['index']['registryIDs']==p.ids and prior['index']['probeVersion']==p.version and
                prior['index']['requestedSeconds']==20 and not prior['index']['timing']['triggerShared'] and
                not prior['index']['stoppedEarly'] and prior['index'].get('continuation',{}).get('round',1)==turn-1 and
                index['continuation']['previousStops']==stops,'wrong prior stream receipt')
        for i,k in enumerate('AB'):
            old=prior['cards'][k]['fields']
            require((p.version<280 or old.get('RingDuoReady')==1) and
                    old['RingClosed']==turn-1 and old['RingFrontKey']==1000 and old['RingEarly']==0 and
                    old['RingLimit']==old['StreamCompleted']==1042 and
                    encoded(before['cards'][i]['probe'])==encoded(dict(p.last[k],**old)),k+' stale stream state')
    if conditioned:
        for i,k in enumerate('AB'):
            reference=dict(binding=tokens[i],table=p.read(k+'-calibration'),trim=p.read(k+'-adc-trim'),
                           front=p.read(k+'-front'))
            require(encoded(read(k+'-front'))==encoded(reference) and
                    fronts[i]['binding']==tokens[i],k+' stale calibration, binding or trim')
            match_front(result['cards'][k]['front'],p.last[k])
    require(encoded(read('before'))==encoded(before),'changed between preparation and stream')
    fields=[result['cards'][k]['fields'] for k in 'AB']
    closed=read('closed')
    for i,k in enumerate('AB'):
        bit=repeat_bit(p.version,fields[i],closed['cards'][i]['probe'])
        if bit is not None:
            fields[i]['RingDuoReady']=bit
        require(not p.last[k].keys() & fields[i].keys(),'prior ring or stream')
        expected=[0x51600000+p.version-5,int(p.ids[i],16),turn,n,fields[i]['StreamStable']]
        require(encoded(read(k+'-commit'))==encoded(expected),k+' receipt mismatch')
    for c,label in enumerate(('after','first-closed','closed')):
        cards=[]
        for i,x in enumerate(before['cards']):
            probe=dict(x['probe'],**fields[i])
            probe['RingClosed']=turn-1+int(i<c)
            if 'RingDuoReady' in fields[i] and i>=c:
                probe['RingDuoReady']=0
            cards.append(dict(x,probe=probe))
        require(encoded(read(label))==encoded(dict(before,cards=cards)),label+' registry mismatch')
    result.update(bindings=tokens,transport='inProcess',pagesPerCard=receipt['pagesPerSection'])
    return result


def verify_binding(root,version,*,final=True,collect=False):
    if __package__:
        from .verify_calibration import NativePair,final_checks
    else:
        from verify_calibration import NativePair,final_checks
    require(108<=version<=304 and not (collect and final),'unknown duo session type')
    p=NativePair(version,Path(root))
    receipt=p.read('AB-duo')
    def prepare(pair):
        if 'noStart' not in receipt and 'fronts' not in receipt['index']:
            return pair.run()
        if __package__:
            from .verify_sense import trials,verify_desk_front
        else:
            from verify_sense import trials,verify_desk_front
        prior=trials(root,version,'front-b',pair=pair)
        prior['frontResponses']=verify_desk_front(pair,prior)
        prior.update(analogTestBusMaster=True,analogWaveformDMA=True,analogTrigger=False)
        return prior
    result=prepare(p)
    original=receipt_path(receipt,version,collect)
    destination=p.path('duo-recording','')
    source=original.parent if collect else destination
    info=inspect_folder(source,p,receipt)
    for k in 'AB':
        p.last[k]=dict(p.last[k],**info['cards'][k]['fields'])
    p.snapshot('duo',aligned=True)
    result['independentSnapshots']+=1
    result.update(duo=info,calibrated=False,externalConnection=False,synchronized=False)
    if 'noStart' in info or info['index']['format']=='SD200U03':
        result.update(analogTrigger=True,analogWaveformDMA='noStart' not in info,phaseVerified=False)
    if collect:
        destination.mkdir(mode=0o700)
        for f in source.iterdir():
            regular(f,MAX_MEMBER)
            with f.open('rb') as a,(destination/f.name).open('xb') as b:
                os.fchmod(b.fileno(),0o600)
                shutil.copyfileobj(a,b)
        fresh=NativePair(version,Path(root))
        prepare(fresh)
        require(encoded(inspect_folder(destination,fresh,receipt))==encoded(info),'local copy mismatch')
    return final_checks(p,result) if final else result


def main():
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('manifest',type=Path)
    ap.add_argument('--fixture',action='store_true',help='accept synthetic members only')
    ap.add_argument('--version',type=int,help='check a session directory and its driver bindings')
    ap.add_argument('--collect',action='store_true',help='import the local folder from the signed receipt')
    ap.add_argument('--through-duo',action='store_true',help='stop before post-session rechecks')
    args=ap.parse_args()
    if (args.version is None and (args.collect or args.through_duo)) or (args.version is not None and args.fixture):
        ap.error('choose a manifest or a session directory with --version')
    try:
        if args.version is None:
            result=(no_start if Path(args.manifest).name=='AB-no-start.json' else verify)(args.manifest,fixture=args.fixture)
        else:
            result=verify_binding(args.manifest,args.version,final=not(args.collect or args.through_duo),collect=args.collect)
    except (ValueError,OSError,TypeError,IndexError,KeyError) as error:
        ap.error(str(error))
    print(json.dumps(result,sort_keys=True,indent=2))


if __name__=='__main__':
    main()
