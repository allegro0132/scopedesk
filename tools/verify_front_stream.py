"""Audit a round of native ScopeDesk streams using two qualified front ends."""
import argparse
import json
from pathlib import Path
from shutil import copyfileobj
from uuid import UUID

if __package__:
    from .verify_ring import inspect, inspect_no_start, same, pairs, match_front, front_fields, HEADER, FRAME, LIMITS, check_stream_order, DOUBLE_SIZE, BULK_SIZE, LARGE_SIZE, EIGHT_SIZE
    from .verify_calibration import NativePair, validate, require, check, final_checks
    from .verify_sense import trials, verify_desk_front
else:
    from verify_ring import inspect, inspect_no_start, same, pairs, match_front, front_fields, HEADER, FRAME, LIMITS, check_stream_order, DOUBLE_SIZE, BULK_SIZE, LARGE_SIZE, EIGHT_SIZE
    from verify_calibration import NativePair, validate, require, check, final_checks
    from verify_sense import trials, verify_desk_front


def files(card,quiet=False):
    return [card+'-'+k+'.json' for k in ('before','front','after','report','closed')]+[
        card+('-no-start.json' if quiet else '.pxstream')]


def content(directory,name):
    path=directory/name
    limit=HEADER+max(LIMITS.values())*FRAME if name.endswith('.pxstream') else 1<<20
    require(path.is_file() and not path.is_symlink() and 0<path.stat().st_size<=limit,
            'missing, oversized or linked '+name)
    return path


def read(directory,name):
    return json.loads(content(directory,name).read_bytes())


def names(card,directory=None):
    def member(name):
        return files(name,directory is not None and (directory/(name+'-no-start.json')).is_file())
    return {'bindings.json',*member('A'),*(member('B') if card=='B' else [])}


def collection(token,card):
    # An archive path is never taken from a driver. Only a canonical local UUID
    # may be used for collection and only a fixed set of files is accepted.
    root=Path.home()/'Library/Application Support/ScopeDesk/SD200'
    source=root/token
    require(source.resolve()==source and source.is_dir() and
            set(x.name for x in source.iterdir())==names(card,source),'unexpected private session contents')
    return source


def copy_verified(source,target,card):
    if card=='A':
        target.mkdir(mode=0o700,exist_ok=False)
    else:
        require(target.is_dir() and not target.is_symlink() and
                {x.name for x in target.iterdir()}==names('A',target),'unverified first stream')
    for k in set(files(card,(source/(card+"-no-start.json")).is_file()))|({'bindings.json'} if card=='A' else set()):
        with content(source,k).open('rb') as src,(target/k).open('xb') as dst:
            copyfileobj(src,dst,1<<20)


def check_recording(directory,pair,name,index,token,status,version,round_no):
    entry=pair.read(name+'-stream-front'+('' if round_no==1 else '-'+str(round_no))+'-desk')
    monitored=version>=237 and 'preview' in entry
    keys={'sessionID','report','preview'} if monitored else {'sessionID','report'}
    require(set(entry)==keys and entry['sessionID']==token,'ScopeDesk response')
    bindings=read(directory,'bindings.json')
    require(type(bindings) is list and len(bindings)==2 and bindings[0]!=bindings[1] and
            all(type(x) is int and 0<x<1<<64 for x in bindings),'binding identifiers')
    old=pair.last[name]
    rid=pair.ids[index]
    require(old.get('AnalogReady')==old.get('TrimReady')==1 and
            old.get('RingClosed',0)==old.get('RingRound',0)==round_no-1 and
            not any(k.startswith(('Sense','Input','Manual','Fast','Live','Edge','Joint','Tick','Depth','Cross'))
                    for k in old),'initial state')
    def part(key):
        return read(directory,name+'-'+key+'.json')
    require(same(part('before'),status),'state changed before stream')
    front=dict(binding=bindings[index],table=pair.read(name+'-calibration'),
               trim=pair.read(name+'-adc-trim'),front=pair.read(name+'-front'))
    require(same(part('front'),front),'stale per-card settings')
    data=validate(front['table'],name,rid,version)
    quiet=directory/(name+'-no-start.json')
    wave=directory/(name+'.pxstream')
    require(not quiet.is_symlink() and not wave.is_symlink() and quiet.is_file()!=wave.is_file(),
            'exactly one recording or no-start receipt required')
    if quiet.is_file():
        require(not monitored,'unexpected preview on expiry')
        raw,extra,details=inspect_no_start(content(directory,quiet.name),table=data)
    else:
        last=[]
        raw,extra,details=inspect(content(directory,wave.name),final_samples=last.append if monitored else None)
        if monitored:
            if __package__:
                from .verify_preview import check as check_preview
            else:
                from verify_preview import check as check_preview
            details['preview']=check_preview(entry['preview'],directory,raw,extra,last[0],allow_raw=True)
    require(same(entry['report'],raw) and same(part('report'),raw),'ScopeDesk file or host report changed')
    check(raw,'identity',card=name,registryID=rid,probeVersion=version)
    check_stream_order(old,pair.last['A'] if index else None,raw['seconds'],
                       'RingFrontStepTag' in extra,passive='RingFrontEdgeTag' in extra,
                       wide=extra.get('RingWindowBytes')==DOUBLE_SIZE,
                       bulk=extra['RingLimit'] if extra.get('RingWindowBytes') in (BULK_SIZE,LARGE_SIZE, EIGHT_SIZE) else None)
    check(extra,'stream source',RingSource=4,StreamPrior=0,RingRound=round_no,RingClosed=round_no,
          RingPrevious=old.get('StreamStable',0))
    require(raw['front']['binding']==bindings[index],'stale service')
    config=front_fields(raw,pairs(raw['summary'])[13][1],table=data)
    match_front(config,old)
    require(round_no>1 or not old.keys()&extra.keys(),'unexpected prior recording')
    updated=dict(old,**extra)
    def state(probe):
        return dict(status,cards=[dict(c,probe=probe) if i==index else c for i,c in enumerate(status['cards'])])
    require(same(part('after'),state(dict(updated,RingClosed=round_no-1))) and
            same(part('closed'),state(updated)),'invalid stream close or unrelated transition')
    return state(updated),details,bindings


def verify_183_stop(p, result, directory, status, bindings):
    """A was sealed. B entered its first window but published no samples."""
    from hashlib import sha256
    require(p.version == 183 and len(result['recordings']) == 1
            and {x.name for x in directory.iterdir()} == names('A'), 'unexpected v183 recording')
    empty = p.path('B-stream-front-desk')
    require(empty.is_file() and not empty.is_symlink() and empty.stat().st_size == 0,
            'unexpected B response')
    absent = ('B-stream-front-verified', 'A-stream-front-2-desk', 'desk-stream-front',
              'A-recheck-both', 'B-recheck-both', 'both', 'host-both', 'preflight', 'live', 'host-live')
    require(not any(p.path(n).exists() or p.path(n).is_symlink() for n in absent), 'activity after v183 stop')
    failed = p.root/'v183-closed-b'
    expected = {
        'B-INCOMPLETE.txt': 'e620076f81a7b291ae28ec25017ec0f4e38ad7b5066e66356fedc522d0cc3a8e',
        'B-front.json': 'f219ae968b400e7411e05487aa71dfd2bb585053cd8f6f7c90ec01e6127e721c',
        'B-before.json': '370d5ff04582d1510c352c30cea1e1fa4b0b37ffbbb7362fb2a25b0b072ee14d',
        'B.incomplete': '4fe7b59af6de3b665b67788cc2f99892ab827efae3a467342b3bb4e3bc8e5bfe',
        'B-failed.json': '29d47fc8dc603e58250997f7bea2824497fde519d8a87fc7cbfae1895bcb76bb',
    }
    require(failed.is_dir() and not failed.is_symlink() and
            {x.name for x in failed.iterdir()} == set(expected), 'unexpected incomplete folder')
    for name, digest in expected.items():
        require(sha256(content(failed, name).read_bytes()).hexdigest() == digest, 'changed B stop evidence')
    settings = dict(binding=bindings[1], table=p.read('B-calibration'),
                    trim=p.read('B-adc-trim'), front=p.read('B-front'))
    after = p.read('host-stream-front-b')
    require(same(read(failed, 'B-before.json'), status) and same(read(failed, 'B-front.json'), settings)
            and same(read(failed, 'B-failed.json'), after), 'unexpected B state or settings')
    old = p.last['B']
    now = after['cards'][1]['probe']
    delta = {k: v for k, v in now.items() if k not in old}
    digest = sha256(json.dumps(delta, sort_keys=True, separators=(',', ':')).encode()).hexdigest()
    require(digest == '2c83505b72bd286a9f901143201c0ce7394e884f408fc1e0419d052601e7e962' and
            same(now, dict(old, **delta)) and now['PCICommand'] == 0, 'different v183 stop')
    check(delta, 'B first window', StreamEntered=1, StreamCompleted=0, StreamReady=0,
          StreamDivisor=750, StreamFailure=1, StreamIdle=1, StreamStopped=65535, StreamRetained=0,
          StreamRestored=1, RingFrontFailure=0, RingFrontReturned=1, RingHighWater=0, RingClosed=0)
    p.last['B'] = now
    p.snapshot('stream-front-b', aligned=True)
    result['independentSnapshots'] += 1
    result['hostSnapshots'] += 2
    result.update(stoppedAt='stream-front-b', publishedCards=['A'], completePair=False,
                  incompleteBytes=content(failed, 'B.incomplete').stat().st_size, streamStop=delta)
    return result


def verify_198_stop(p,result,status,bindings):
    """Both first files are complete. The next A file is diagnostic evidence only."""
    from hashlib import sha256
    if __package__:
        from .verify_ring import FIXED, FRAME, HEADER, OVERLAP, STEP, TAIL
    else:
        from verify_ring import FIXED, FRAME, HEADER, OVERLAP, STEP, TAIL
    require(p.version==198 and len(result['recordings'])==1 and
            set(next(iter(result['recordings'].values())))=={'A','B'},'missing first v198 stream pair')
    failed=p.root/'v198-closed-a'
    expected={
        'A-INCOMPLETE.txt': 'ff35861fc751aad1aef6560476d7d5167fcafc530f4d4bd059c0a7e757a54bd7',
        'A-before.json': 'e9f27fb2d71dd1cf436ceea095d986a42e3fc3cea61c4b7190057842d781c87e',
        'A-driver-stop.json': '8d1ddb00145c4f67d7836b6a389c20df9a073589ec6e14b92ea2a70a85ed85b9',
        'A-failed.json': 'a2f10eeaa1d5f49c698f2dbe655cc5806e871c2d5a87c0357d7b3c9518ea0281',
        'A-front.json': '3b4c525e26f810f0a41f9dd7bd8531af2c06c662da38e54e68e154e5283b4328',
        'A.incomplete': 'a39e7f25321d42331e6f05292fa2120ac55687a317874a41dd5ab43d83b62545',
        'bindings.json': 'fe037dfb33303f395158d0c24ef3c880c462f40ec019e7d3c44ebf6aba0c6b18',
    }
    require(failed.is_dir() and not failed.is_symlink() and
            set(x.name for x in failed.iterdir())==set(expected),'unexpected incomplete A folder')
    partial=failed/'A.incomplete'
    require(partial.is_file() and not partial.is_symlink() and partial.stat().st_size==HEADER+278*FRAME,
            'wrong v198 partial size')
    for name,digest in expected.items():
        path=partial if name=='A.incomplete' else content(failed,name)
        require(sha256(path.read_bytes()).hexdigest()==digest,'changed A stop evidence')
    empty=p.path('A-stream-front-2-desk')
    require(empty.is_file() and not empty.is_symlink() and empty.stat().st_size==0,'unexpected A receipt')
    absent=('A-stream-front-2-verified','B-stream-front-2-desk','stream-front-2-b','host-stream-front-2-b',
            'desk-stream-front','A-recheck-both','B-recheck-both','both','host-both','preflight','live','host-live')
    require(not any(p.path(k).exists() or p.path(k).is_symlink() for k in absent) and
            not any(p.root.glob('v198-stream-front-*/*.pxstream')) and
            set(p.root.glob('v198-?-stream-front-*-desk.json'))=={empty},'activity after v198 stop')
    after=p.read('host-stream-front-2-a')
    front=dict(binding=bindings[0],table=p.read('A-calibration'),trim=p.read('A-adc-trim'),front=p.read('A-front'))
    require(same(read(failed,'bindings.json'),bindings) and same(read(failed,'A-before.json'),status)
            and same(read(failed,'A-front.json'),front) and same(read(failed,'A-failed.json'),after),
            'changed v198 settings or identity')
    old=p.last['A']
    now=after['cards'][0]['probe']
    delta={k:v for k,v in now.items() if old.get(k)!=v}
    digest=sha256(json.dumps(delta,sort_keys=True,separators=(',',':')).encode()).hexdigest()
    require(digest=='0cf4394fd9bf1aa5ff077a69bd7fcf9ad63d9b66dcec5c0afd1d8dacc10dc458' and
            same(now,{**old,**delta}),'different v198 stop')
    check(now,'incomplete A',PCICommand=0,StreamReady=0,StreamFailure=1,StreamIdle=1,StreamDivisor=2500,
          StreamCompleted=278,StreamMatches=277,StreamEntered=279,StreamWindow=278,StreamStep=12,
          StreamStable=0,StreamController=0x53,StreamMasterUS=0,StreamBytes=0,StreamRetained=0,
          StreamRestored=1,StreamStopped=65535,RingFrontReturned=1,RingClosed=1,RingRound=2)
    saved=read(failed,'A-driver-stop.json')
    item=saved['rejected']
    require(saved['format']=='SD200DriverStop1' and saved['sessionID'] not in result['recordings'] and
            (item['kind'],item['identity'],item['version'],item['card'])==('stream',p.ids[0],198,'A') and
            all(now.get(k)==v for k,v in item['counters'].items()),'different v198 driver report')
    with partial.open('rb') as f:
        require(f.read(HEADER)==bytes(HEADER),'incomplete header was sealed')
        tail=b''
        for i in range(now['StreamCompleted']):
            raw=f.read(FRAME)
            require(len(raw)==FRAME and FIXED.unpack_from(raw)[:2]==(i,i*STEP) and
                    TAIL.unpack_from(raw,FRAME-16)[1]==i+1,'invalid diagnostic window')
            payload=raw[FIXED.size:FRAME-16]
            require(not tail or payload[:OVERLAP]==tail,'incomplete data overlap')
            tail=payload[-OVERLAP:]
        require(not f.read(1),'trailing window')
    p.snapshot('stream-front-2-a',changed='A',aligned=True)
    result['independentSnapshots']+=1
    result['hostSnapshots']+=2
    result.update(stoppedAt='stream-front-2-a',clockSweepComplete=False,completedRounds=1,
                  incompleteBytes=partial.stat().st_size,stoppedRecordingPublished=False,
                  stoppedWindowMaster=False,streamStop=delta)
    return result


def verify_118_stop(p,result,through,collect):
    """Preserve the failed final readiness check. No waveform was published."""
    require(p.version==118 and through in ('stream-front-a','live') and not collect,'v118 stopped')
    old=p.last['A'].copy()
    require(old.get('TrimReady')==1 and old.get('AnalogRangeMV')==10000 and
            not any(k.startswith(('Ring','Stream')) for k in old),'unexpected v118 predecessor')
    fields=dict(RingAck=1041,RingClosed=0,RingEarly=0,RingFrontAtArm=24,RingFrontCap0=44667,
                RingFrontCap1=48225,RingFrontCommands=20,RingFrontFailure=0,RingFrontIdleChecks=3,
                RingFrontKey=10000,RingFrontOffset0=31787,RingFrontOffset1=32384,RingFrontPhase=5,
                RingFrontReady=0,RingFrontReadyPolls=276,RingFrontReleaseUS=95695,
                RingFrontReturned=1,RingFrontSetupUS=108054,RingFrontWaitUS=193100,RingFrontWrites=44,
                RingHighWater=5,RingLimit=1042,RingPrevious=0,RingRound=1,RingSource=4,
                StreamBias=0,StreamCompleted=1042,StreamDivisor=1250,StreamEntered=1042,StreamFailure=20,
                StreamFlags=0x7c7f,StreamIdle=1,StreamMatches=1041,StreamPrior=0,StreamReads=6499,
                StreamReady=0,StreamRestored=1,StreamRetained=0,StreamStable=32040576,StreamStopped=65535,
                StreamWrites=3285)
    empty=p.path('A-stream-front-desk')
    require(empty.is_file() and not empty.is_symlink() and empty.stat().st_size==0,'v118 host result')
    absent=[p.path(n) for n in ('A-stream-front-verified','B-stream-front-desk','stream-front-b',
                                'host-stream-front-b','desk-stream-front','A-recheck-both','B-recheck-both',
                                'both','host-both','live','host-live','preflight')]
    for f in absent+[p.root/'v118-stream-front']:
        require(not f.exists() and not f.is_symlink(),'activity after rejected stream')
    p.snapshot('stream-front-a',changed='A',aligned=True)
    require(same(p.last['A'],dict(old,**fields)),'unexpected v118 stream stop')
    result['independentSnapshots']+=1
    result.update(stoppedAt='stream-front-a',recordingPublished=False,peerAttempted=False,
                  streamStop=fields)
    return result


def verify_binding(root,version,through='live',*,collect=False):
    require(type(version) is int and 118<=version<=290,'unsupported conditioned stream version')
    require(not collect or through!='live','collect one completed stream at a time')
    root=Path(root)
    p=NativePair(version,root)
    result=trials(root,version,'front-b',pair=p)
    result['frontResponses']=verify_desk_front(p,result)
    status=p.read('host-front-b')
    result.update(analogTestBusMaster=True,analogWaveformDMA=True,analogTrigger=False,calibrated=False,
                  synchronized=False,timebaseVerified=False,transport='conditionedRing',recordings={})
    if version==118:
        return verify_118_stop(p,result,through,collect)
    bindings=None
    for n in range(1,17):
        suffix='' if n==1 else '-'+str(n)
        label='stream-front'+suffix
        directory=root/f'v{version}-{label}'
        if n>1 and not (root/f'v{version}-A-{label}-desk.json').exists():
            break
        if version==198 and n==2:
            require(through=='live' and not collect,'v198 stopped')
            return verify_198_stop(p,result,status,bindings)
        token=p.read('A-'+label+'-desk')['sessionID']
        require(type(token) is str and UUID(token).version==4 and str(UUID(token)).upper()==token and
                token not in result['recordings'],'invalid or reused session')
        result['recordings'][token]={}
        for i,name in enumerate('AB'):
            step=label+'-'+name.lower()
            if version == 183 and n == 1 and i == 1 and through == 'live' and not collect:
                return verify_183_stop(p, result, directory, status, bindings)
            if collect and through==step:
                source=collection(token,name)
                if i:
                    from filecmp import cmp
                    for k in names('A',directory):
                        require(cmp(content(directory,k),content(source,k),shallow=False),'first stream changed')
                check_recording(source,p,name,i,token,status,version,n)
                copy_verified(source,directory,name)
            require(directory.is_dir() and not directory.is_symlink(),'missing session')
            status,details,both=check_recording(directory,p,name,i,token,status,version,n)
            if 'start' in details['front']:
                require(version>=206 and n==1,'repeated comparator stimulus')
                if details['front']['start']['source']=='analogInputEdge':
                    result.update(analogTrigger=True,transport='analogInputRing',injectedStep=False)
                else:
                    result.update(analogTrigger=True,transport='analogStartRing')
            require(bindings in (None,both),'driver binding changed')
            bindings=both
            p.last[name]=status['cards'][i]['probe']
            p.snapshot(step,aligned=True)
            require(same(status,p.read('host-'+step)),'state after host exited')
            result['recordings'][token][name]=details
            result['independentSnapshots']+=1
            result['hostSnapshots']+=3
            if i or through==step:
                require({x.name for x in directory.iterdir()}==names(name,directory),'unexpected archived file')
            if through==step:
                return result
    require(through=='live','invalid stop')
    require(same(p.read('desk-stream-front'),p.read('desk-front')),'ScopeDesk cache')
    return final_checks(p,result)


if __name__=='__main__':
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('path',type=Path)
    ap.add_argument('--version',type=int,required=True)
    ap.add_argument('--through',default='live')
    ap.add_argument('--collect',action='store_true')
    args=ap.parse_args()
    print(json.dumps(verify_binding(args.path,args.version,args.through,collect=args.collect),
                     sort_keys=True,indent=2,allow_nan=False))
