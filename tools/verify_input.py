"""Offline independent review of a 1, 2, 4, 8 or 16-record input or expiry."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import struct
from uuid import UUID

if __package__:
    from .verify_sense import identical, settings, trials, verify_desk_front
    from .verify_analog import SUPPORTED_PRESET_VERSION, unpack_sweep
    from .verify_calibration import NativePair, final_checks, require, validate
    from .verify_full_analog import (HEADER, PAGE, SLOT, PRE, canonical, read_pages,
                                     validate_report, verify_trim, event_payload)
else:
    from verify_sense import identical, settings, trials, verify_desk_front
    from verify_analog import SUPPORTED_PRESET_VERSION, unpack_sweep
    from verify_calibration import NativePair, final_checks, require, validate
    from verify_full_analog import (HEADER, PAGE, SLOT, PRE, canonical, read_pages,
                                    validate_report, verify_trim, event_payload)

SERIES = 1 << 59
WINDOW_BITS = 3 << 57


def observation(word, version, allow):
    selected = (word >> 57) & 3
    require(not selected or (selected <= 2 and allow and 269 <= version <= SUPPORTED_PRESET_VERSION
            and (word & 0xffffffff) == 0x51600000 + version - 5 and not word & SERIES
            and not (word >> 36) & 15), 'manual edge wait window or API')
    return (40000,100000,200000)[selected], (2,5,9)[selected] * SLOT

PAIR, EXPIRED = 0x5160f103, 0x5160f104
MARKERS={0x5160f10e:1,PAIR:2,0x5160f10a:4,0x5160f10c:8,0x5160e101:16}


def origin(word,version,allow=True):
    code=((word>>40)&15)-1
    require(code==0 or (1<=code<=3 and allow and version>=158), 'input pre-trigger or API')
    return code


def holdoff(word,version,allow=True):
    code=(word>>48)&15
    require(not code or (allow and 167<=version<=SUPPORTED_PRESET_VERSION and code<=4), 'holdoff or API')
    return (0,390625,781250,1562500,3125000)[code]


def wait_fields(word,version,allow=True):
    wait=(word>>36)&7
    again=bool((word>>39)&1)
    holdoff(word,version,allow)
    series=bool(word&SERIES)
    require(not series or (allow and 168<=version<=SUPPORTED_PRESET_VERSION and
                            1<=wait<=4 and not again),'completed series context')
    observation(word, version, allow)
    tag=((word&~(SERIES|WINDOW_BITS))>>32)&~0xf00f0
    base=tag-256*origin(word,version,allow)
    require(not wait or (allow and 161<=version<=SUPPORTED_PRESET_VERSION and wait<=4), 'manual wait number or API')
    require(not again or (0<wait<4 and base-1 in MARKERS), 'invalid wait eligibility')
    return wait,again,base


def target(word,version,allow=True):
    arm,renew,tag=wait_fields(word,version,allow)
    n=MARKERS.get(tag,MARKERS.get(tag-1))
    require(n is not None and (n==2 or (allow and version>=(157 if n==1 else 155))), 'input count or API')
    limit,_=observation(word,version,allow)
    extended=limit!=40000 and version>=270
    if n==16:
        require(196<=version<=SUPPORTED_PRESET_VERSION and (word&0xffffffff)==0x51600000+version-5
                and (version>=229 or (not arm and not renew)) and (extended or not holdoff(word,version,allow)),
                'sixteen-record wait or API')
    require(not word&SERIES or n==2 or version>=267,'completed series depth')
    ticks=holdoff(word,version,allow)
    budget=limit if extended else 40000
    require(not ticks or (n>1 and (n-1)*ticks+330001<budget*625//4),'holdoff exceeds wait')
    return n


def fixed_route(rx, mux, version):
    return rx == 0x46 and (mux == 0x6000f or (version >= 192 and mux == 0))


def decode(words, data, name, rid, version, span, transfers, *, band=20, fixture=False, other=None):
    require(name in ('A', 'B') and type(rid) is str and 0<int(rid,16)<1<<64 and
            rid==hex(int(rid,16)) and type(version) is int and type(fixture) is bool and version>=(112 if fixture else 113) and
            type(transfers) is int and type(words) is list and len(words)==16 and
            all(type(x) is int and 0<=x<1<<64 for x in words), 'receipt type')
    a=[x&0xffffffff for x in words]
    b=[x>>32 for x in words]
    require((other is None or not fixture) and
            unpack_sweep(b[2],version)==((span,band),other or (span,band)),'input preset')
    cfg,_,n,delay=settings(data,span,a[2],band,version=version,receive=True,other=other)
    offsets=cfg.pop('offsetDAC')
    deadline, bound = observation(words[0],version,not fixture)
    interval=deadline//80
    cadence,polls=divmod(b[8],65536)
    require(cadence == (interval if deadline != 40000 else 0),'poll interval disagrees with deadline')
    done=b[6]
    if __package__:
        from .verify_manual import held_latch
    else:
        from verify_manual import held_latch
    term,ac=divmod(a[2]>>24,4)
    loads=(term&1)+(term>>1)
    load=term if version>=172 else 0
    expected=0xc03^load
    proof=expected | (0xc03<<16 if load else 0)
    latch=held_latch(span,ac,term,other=other[0] if other else None)
    count=target(words[0],version,not fixture)
    require(a[0]==0x51600000+version-5 and words[1]==int(rid,16) and
            a[3]==offsets[0]+(offsets[1]<<16) and
            b[3]==cfg['lowDAC']+(cfg['highDAC']<<16) and a[4]==2*n+8+2*loads and b[4]==delay and
            a[7]==n and delay+done<=b[7]<=1500000 and a[8]==((n+10+loads)|(latch<<16)) and
            1<=polls<=81 and 0<done and a[6]<40000 and done>=a[6]+interval*(polls-1),'centered front end')
    position=origin(words[0],version,not fixture)
    attempt,again,base=wait_fields(words[0],version,not fixture)
    full=base in MARKERS
    series=bool(words[0]&SERIES)
    repeated=series and attempt>1
    if fixture:
        require(not latch and full and a[13]==2 and a[12]>=184+2*n+polls and b[12]==60+a[4]+polls*2,'model budget')
    if full:
        records=count
        if count==16 or deadline!=40000:
            needed=330001+(count-1)*max(330001,holdoff(words[0],version,not fixture))
            require(done*157+512>=needed,'impossible train duration')
        require(689*records<=transfers<=692*records and done<deadline and a[5]==0x7fff and b[5]==proof and
                a[9] in (3,5,6,10) and not b[9]&~0x468 and b[9]&(1<<a[9]) and b[9]&1024 and
                bin(b[9]).count("1")<=polls and a[10]==10 and b[10]==1 and a[11]==b[11]==count and
                polls<=a[12]<=3082 and a[4]<=b[12]<=1872 and
                (a[13]==0x3c076 if attempt>1 else a[13] in ((2,) if series else (0,2,0x4000))) and b[13] in (2,0x3c076) and
                fixed_route(a[14],b[14],version) and (a[15],b[15])==(0x10df,0x11df),'all records closed')
    else:
        records=a[10]
        require(transfers==0 and deadline<=done<deadline+10000 and a[5]==0x7d7f and
                (b[5]==proof and a[12]==expected if load else 0<b[5]<=65535) and
                not b[5]&0x100 and 64<=a[9]<bound and not a[9]%8 and
                (not b[9] or a[9]<=b[9]<bound and not b[9]%8) and
                records==b[10]<count and a[11] in (3,5,6) and b[11]==1 and
                0<a[12]<=65535 and not a[12]&0x100 and not b[12]&~0x68 and
                b[12]&(1<<a[11]) and bin(b[12]).count("1")<=polls and
                (a[13],b[13],a[14])==(0x281,0xc0,3) and 1<=b[14]<=512 and
                a[15]&~0x40000==0x402 and
                (b[15] in (0,40*count) if repeated else b[15]<=40 and not b[15]%8),'clean expiry')
    if again:
        require(not full and not records and b[9]>0 and a[11]==5 and not b[12]&~0x28 and
                b[5]==proof and a[12]==expected, 'missing proof of a quiet stop')
    fields=dict(InputReady=1,InputPhase=4 if full else 5,InputFailure=0,InputReadFailure=0,
                InputControl=0,InputStage=10,InputKey=cfg['key'],InputRangeMV=cfg['rangeMV'],
                InputRecords=records,InputPolls=polls,InputObservedUS=done,
                InputEventBytes=40*count*full,InputMaster=int(full),InputRestored=1,InputRetained=0,
                InputPages=53*count*full,InputFrames=689*count*full,InputTransfers=transfers)
    if deadline != 40000:
        fields['InputDeadlineUS']=deadline
    if series:
        fields.update(InputSeries=1,InputCanPair=int(full and attempt<4 and b[13]==0x3c076))
    if attempt:
        fields.update(InputArm=attempt,InputCanWait=int(again))
    ticks=holdoff(words[0],version,not fixture)
    if ticks:
        fields['InputHoldoffTicks']=ticks
    if position:
        fields['InputOrigin']=position
    if count!=2:
        fields['InputTarget']=count
    return dict(cfg,card=name,registryID=rid,tableSHA256=sha256(data).hexdigest(),
                words=words,fields=fields,records=records,waitUS=done)


def centered_header(file, magic):
    require(magic in (b'SD200P01',b'SD200I01',b'SD200M01',b'SD200T01',b'SD200B01'),'unsupported full-rate input')
    fixture=magic==b'SD200P01'
    raw=file.read(HEADER)
    require(len(raw)==HEADER and raw[:8]==magic,'input file type')
    n=struct.unpack_from('<Q',raw,8)[0]
    meta=raw[48:48+n]
    require(0<n<=HEADER-48 and not any(raw[48+n:]) and sha256(meta).digest()==raw[16:48],
            'input header integrity')
    doc=json.loads(meta)
    require(set(doc)=={'source','summary'} and canonical(doc)==meta,'canonical input header')
    src,summary=doc['source'],doc['summary']
    if magic==b'SD200T01':
        require(type(src) is dict and set(src)=={'local'},'return envelope')
        src=src['local']
    required={'source','table','front','receipt'}
    if not fixture:
        required.update(('trim','bindings'))
    require(set(src)==required and src['source']==('fixture' if fixture else 'directDMA'),'input provenance')
    table=src['table']
    name,rid,version=table['card'],table['registryID'],table['version']
    data=validate(table,name,rid,version)
    ids=[]
    if not fixture:
        ids=src['bindings']
        require(type(ids) is list and len(ids)==2 and ids[0]!=ids[1] and
                all(type(x) is str and 0<int(x,16)<1<<64 and x==hex(int(x,16)) for x in ids),
                'service bindings')
        verify_trim(src['trim'],data,name,rid,version)
    front,_=validate_report(src['front'],'front-'+name.lower(),data,rid,version)
    receipt=src['receipt']
    require(type(receipt) is list and len(receipt) in (59,64,74,78,94,106,126,134,162,194,330) and
            all(type(x) is int and 0<=x<1<<64 for x in receipt),'event header size')
    depth=target(receipt[0],version,not fixture) if magic==b'SD200I01' else 2
    if magic==b'SD200B01':
        count={0x5160b304:4,0x5160b308:8,0x5160b310:16}.get(receipt[0]>>32)
        require(count and version>=(185 if count==4 else 239) and len(receipt)==58+17*count,'burst metadata count')
    elif magic==b'SD200M01' and version>=182:
        depth={0x5160f107:2,0x5160b104:4,0x5160b108:8,0x5160b110:16}.get(receipt[0]>>32)
        require(depth and (depth!=16 or version>=197) and len(receipt)==50+7*depth,'local metadata count')
    else:
        require(len(receipt)==54+5*depth,'event metadata count')
    return src,summary,table,name,rid,version,data,ids,front,receipt


def read_file(file, *, session=None, retain=None, fixture=False, context=None):
    require(type(fixture) is bool and (not fixture or session is None),'model not permitted in hardware session')
    src,summary,table,name,rid,version,data,ids,front,receipt=centered_header(
        file,b'SD200P01' if fixture else b'SD200I01')
    if 'rangesMV' in front:
        (mv,band),other=zip(front['rangesMV'],front['filtersMHz'])
    else:
        mv,band,other=front['rangeMV'],front['filterMHz'],None
    config=decode(receipt[:16],data,name,rid,version,mv,summary['physicalReads'],band=band,fixture=fixture,other=other)
    n=target(receipt[0],version,not fixture)
    require(config['records']==n,'missing input records')
    minimum=config['fields'].get('InputHoldoffTicks',0)
    series=bool(receipt[0]&SERIES)
    attempt=config['fields'].get('InputArm',0)
    raw=receipt[16:]
    prior=0
    round_words=(0,0,0)
    if series and attempt>1:
        # After all 5*N event cells, the reserved host word encodes
        # the previous reference and either zero or the retained depth.
        padding=32+5*n
        code,prior=divmod(raw[padding],1<<61)
        require(code in (0,n.bit_length()) and prior>160000,'invalid prior capture')
        initial=n if code else 0
        raw[padding]=0
        round_words=(attempt+(config['key']<<32),prior,0x3c076+(initial<<32))
    _,events=event_payload(raw,centered_us=config['waitUS'],records=n,
                          centered_limit=config['fields'].get('InputDeadlineUS',40000),
                          load_mask=config['key']>>26 if version>=172 else 0,
                          ordered=series or bool(minimum) or 'InputOrigin' in config['fields'],
                          repeated_analog=bool(prior),series_previous=prior)
    require(receipt[-2]-receipt[-3]<=receipt[7]>>32,'event interval')
    high,low=struct.unpack_from('<II',data,8040)
    require(60<=low<high<=200,'TDC calibration')
    positions=[]
    code=origin(receipt[0],version,not fixture)
    pre,lead,trail=((PRE,160000,170001),(659984,82498,247503),
                    (1319968,164996,165005),(1979952,247494,82507))[code]
    require(not prior or events[2][0]>=prior+max(trail,170001),'capture overlaps previous post-trigger interval')
    previous=0
    for i in range(n):
        start,ref,stop,tdc,duplicate=[events[k][i] for k in (2,3,4,5,7)]
        require(not previous or ref-previous>=minimum,'reference inside holdoff')
        ticks=ref-start
        limit=config['fields'].get('InputDeadlineUS')
        maximum=limit*157+512 if limit else 16*(2*SLOT//n)//64
        require(0<start<ref==duplicate and (not previous or start>=previous+trail) and
                lead<=ticks<=maximum and trail<=stop-ticks<=trail+8 and
                ((tdc>>12)-ref==-19 or 0<=(tdc>>12)-ref<128),'event geometry')
        first=(16*ticks+((tdc>>8)&15)-int((tdc&255)>low))//2-pre
        require(first>=0,'pretrigger')
        positions.append((first*8,stop*64))
        previous=ref
    require(previous-events[2][0]+trail<=config['waitUS']*(157 if n==16 or limit else 200)+512,'event freshness')
    if session:
        p,card,report=session
        require(p.version==version and name==card and identical(config,report),'wrong board')
        for k,suffix in [('table','calibration'),('trim','adc-trim'),('front','front')]:
            require(identical(src[k],p.read(name+'-'+suffix)),'wrong '+k)
    sections=[] if retain is not None else None
    result=read_pages(file,summary,receipt[0],int(rid,16),positions,config['input'],
                      config['rising'],config['key'],round_words,retain=sections)
    require(not file.read(1),'trailing bytes')
    if retain is not None:
        retain.extend(sections)
    if context is not None:
        if series:
            context['previousPair']=prior
            context['eventCells']=receipt[48:48+5*n]
        context.update(pre=pre,data=data,front=front,tableHash=table['sha256'],first=[p[0]//8 for p in positions],
                       tdcWords=events[5][:n],
                       name=name,rid=rid,version=version,origin=src['source'])
    return dict(receipt=config,bindings=ids,summary=result,referenceTicks=events[3],
                timebaseVerified=False,physicalChannelsVerified=False,calibrated=False)


def verify_series(paths, *, evidence=None):
    """Verify a series from round one. Each file must stand on its own."""
    require(1<=len(paths)<=4,'expected one to four files starting with series1')
    expected=None
    prior=0
    rows=[]
    pending=[]
    for number,path in enumerate(paths,1):
        context={}
        with Path(path).open('rb') as file:
            result=read_file(file,context=context)
        receipt=result['receipt']
        fields=receipt['fields']
        require(fields.get('InputSeries')==1 and fields['InputArm']==number and
                receipt['records']==fields.get('InputTarget',2) and
                len(result['referenceTicks'])==receipt['records'],'missing, duplicate or reordered capture')
        require(context.get('previousPair')==prior,'previous reference mismatch')
        fixed=(context['version'],receipt['records'],receipt['key'],result['bindings'],receipt['card'],
               receipt['registryID'],receipt['tableSHA256'],context['front'],
               fields.get('InputOrigin',0),fields.get('InputHoldoffTicks',0))
        if number==1:
            expected=fixed
        else:
            require(rows[-1]['receiverReady'] and identical(fixed,expected),'changed inputs or stopped receiver')
        ticks=result['referenceTicks']
        rows.append(dict(round=number,previousReference=prior,referenceTicks=ticks,
                         receiverReady=bool(fields.get('InputCanPair')),
                         pages=result['summary']['pages'],bodySHA256=result['summary']['bodySHA256']))
        if evidence is not None:
            pending.append(dict(version=context['version'],words=context['eventCells'],
                                first=context['first'],origin=fields.get('InputOrigin',0),
                                tdc=struct.unpack_from('<II',context['data'],8040),
                                transfers=fields['InputTransfers'],splits=result['summary']['splitWindows']))
        prior=ticks[-1]
    if evidence is not None:
        evidence.extend(pending)
    return dict(card=receipt['card'],registryID=receipt['registryID'],bindings=result['bindings'],
                key=receipt['key'],tableSHA256=receipt['tableSHA256'],rounds=rows,
                totalRecords=receipt['records']*len(rows),timebaseVerified=False,physicalChannelsVerified=False,calibrated=False)


def arm_suffix(ordinal):
    require(type(ordinal) is int and 1<=ordinal<=4,'invalid arm ordinal')
    return '' if ordinal==1 else '-'+str(ordinal)


def saved_attempts(root,version,name):
    # Desk tickets, read-only caches and both snapshots must cover the
    # same consecutive attempts. Starting B closes the A side.
    if version<229:
        return (1,)
    prefix=f'v{version}-'
    stems=(name+'-input{}-desk',name+'-input{}-cache','input-'+name.lower()+'{}',
           'host-input-'+name.lower()+'{}')
    def files(stem):
        return {p.name for p in Path(root).glob(prefix+stem.format('*')+'.json')}
    names=[files(stem) for stem in stems]
    count=len(names[0])
    require(1<=count<=4,'missing or extra waits')
    ordinals=tuple(range(1,count+1))
    for stem,found in zip(stems,names):
        require(found=={prefix+stem.format(arm_suffix(i))+'.json' for i in ordinals},
                'gap in archived arm sequence')
        for filename in found:
            path=Path(root)/filename
            require(path.is_file() and not path.is_symlink(),'invalid arm evidence')
    return ordinals


def check_continuation(previous,current,ordinal,version):
    fields=current['fields']
    if ordinal==1:
        require(previous is None and fields.get('InputArm',1)==1,'missing initial wait')
        return
    require(version>=229 and type(ordinal) is int and 2<=ordinal<=4 and previous is not None,
            'invalid wait successor')
    prior=previous['fields']
    require(prior.get('InputArm')==ordinal-1 and fields.get('InputArm')==ordinal and
            prior.get('InputCanWait')==1 and prior['InputRecords']==prior['InputMaster']==0 and
            prior['InputRestored']==1 and prior['InputRetained']==0 and
            not any(k in prior or k in fields for k in ('InputSeries','InputCanPair','InputHoldoffTicks')) and
            prior.get('InputTarget')==fields.get('InputTarget')==16 and
            prior.get('InputOrigin',0)==fields.get('InputOrigin',0) and
            {k:v for k,v in previous.items() if k not in ('records','fields','waitUS','words')}==
            {k:v for k,v in current.items() if k not in ('records','fields','waitUS','words')},
            'non-renewable or changed sixteen-record wait')


def verify_binding(root,version,through='live'):
    require(type(version) is int and version>=113,'invalid receiver version')
    p=NativePair(version,Path(root))
    result=trials(root,version,'front-b',pair=p)
    result['frontResponses']=verify_desk_front(p,result)
    result.update(centeredInput=True,inputs={})
    seen=[]
    used=set()
    bindings=None
    for name,rid in zip('AB',p.ids):
        old=p.last[name].copy()
        require(old.get('TrimReady')==1 and not any(k.startswith(('Sense','Input')) for k in old),
                'predecessor')
        data=validate(p.read(name+'-calibration'),name,rid,p.version)
        receipts=[]
        prior=None
        for number in saved_attempts(root,version,name):
            suffix=arm_suffix(number)
            phase='input-'+name.lower()+suffix
            old=p.last[name].copy()
            entry=p.read(name+'-input'+suffix+'-desk')
            token=entry['sessionID']
            uid=UUID(token)
            require(set(entry)=={'sessionID','result'} and uid.version==4 and
                    str(uid).upper()==token and token not in used,'desktop session')
            used.add(token)
            raw=entry['result']
            report=raw['report']
            wave=raw.get('recording')
            if 'AnalogSweep' in old:
                (mv,band),other=unpack_sweep(old['AnalogSweep'],p.version)
                require('AnalogRangeMV' not in old and 'AnalogBandwidthMHz' not in old and
                        (mv,band,other[0],other[1])==tuple(old[k] for k in
                            ['AnalogRange0MV','AnalogBandwidth0MHz','AnalogRange1MV','AnalogBandwidth1MHz']),
                        'split receiver state')
            else:
                mv,band,other=old['AnalogRangeMV'],old.get('AnalogBandwidthMHz',20),None
            actual=decode(report['words'],data,name,rid,p.version,mv,
                          0 if wave is None else wave['physicalReads'],band=band,other=other)
            require(identical(actual,report) and identical(actual,p.read(name+'-input'+suffix+'-cache')),'cache')
            check_continuation(prior,actual,number,version)
            path=Path(root)/f'v{version}-{name}{suffix}.pxinput'
            if actual['fields']['InputMaster']:
                require(set(raw)=={'recording','report'} and path.is_file() and not path.is_symlink() and
                        path.stat().st_size==HEADER+53*actual['records']*PAGE,'missing waveform')
                with path.open('rb') as f:
                    capture=read_file(f,session=(p,name,report))
                require(identical(wave,capture['summary']) and
                        bindings in (None,capture['bindings']),'recording drift')
                bindings=capture['bindings']
            else:
                require(set(raw)=={'report'} and not path.exists() and not path.is_symlink(),
                        'unexpected waveform for expiry')
            p.snapshot(phase,changed=name,aligned=True)
            require(identical(p.last[name],dict(old,**actual['fields'])),'registry transition')
            result['inputs'][name]=dict(sessionID=token,**raw)
            result['independentSnapshots']+=1
            prior=actual
            receipts.append(result['inputs'][name])
            if through==phase:
                return result
        seen.append(prior)
        if len(receipts)>1:
            result.setdefault('inputAttempts',{})[name]=receipts
    require(through=='live','invalid stop')
    before=p.read('desk-front').copy()
    before['inputChecks']=seen
    require(identical(before,p.read('desk-input')),'ScopeDesk mismatch')
    result.update(analogTestBusMaster=any(x['fields']['InputMaster'] for x in seen),
                  analogWaveformDMA=any(x['fields']['InputMaster'] for x in seen))
    return final_checks(p,result)


if __name__=='__main__':
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('path',type=Path)
    ap.add_argument('--version',type=int)
    ap.add_argument('--series',nargs='*',type=Path,help='check the first file followed by up to three subsequent .pxinput files')
    ap.add_argument('--through',choices=('live',)+tuple('input-'+name+arm_suffix(n) for name in 'ab' for n in range(1,5)),default='live')
    args=ap.parse_args()
    try:
        if args.series is not None:
            require(args.version is None and args.through=='live','expected series files only')
            parsed=verify_series([args.path,*args.series])
        elif args.version is not None:
            parsed=verify_binding(args.path,args.version,args.through)
        else:
            require(args.through=='live','a file does not have an intermediate phase')
            with args.path.open('rb') as file:
                parsed=read_file(file)
        print(json.dumps(parsed,indent=2,allow_nan=False))
    except (ValueError,TypeError,KeyError,IndexError,RuntimeError,OSError,OverflowError,struct.error) as exc:
        ap.error(str(exc))
