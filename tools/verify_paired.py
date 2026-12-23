"""Verify a paired internal capture using only the card tables, events and DMA packets."""
import argparse
import base64
import io
import json
import os
from uuid import UUID
import struct
import sys
from hashlib import sha256
from pathlib import Path

if __package__:
    from .verify_full_analog import PRE, SLOT, PAGE, canonical, read_pages, validate_source
    from .verify_calibration import require, validate
    from .verify_session import check
    from .verify_trim import verify as verify_trim
    from .verify_analog import validate_report,coefficients,unpack_preset,unpack_sweep,pack_preset,transition_us
    from .verify_cross import verify_burst, pair
    from .verify_edge_record import event_payload
else:
    from verify_full_analog import PRE, SLOT, PAGE, canonical, read_pages, validate_source
    from verify_calibration import require, validate
    from verify_session import check
    from verify_trim import verify as verify_trim
    from verify_analog import validate_report,coefficients,unpack_preset,unpack_sweep,pack_preset,transition_us
    from verify_cross import verify_burst, pair
    from verify_edge_record import event_payload


HEADER=131072
SIZE=HEADER+212*PAGE
BURST_SIZE=HEADER+424*PAGE
FIXED_FILES={b'SD200J02':2,b'SD200J04':4,b'SD200J07':8,b'SD200J08':16}
# count -> header length, first version, capture marker, maximum holdoff code
FIXED_GEOMETRY={2:(144,143,0x5160f108,4),4:(160,201,0x5160b410,3),
                8:(192,265,0x5160b470,2),16:(248,265,0x5160b480,0)}
STEP_FILES={b'SD200J03':4,b'SD200J05':8,b'SD200J06':16}
PAIRED_SIZES=(SIZE,)+tuple(HEADER+n*106*PAGE for n in STEP_FILES.values())


def header(data, *, fixed=False, burst=False, four=False, input_slots=None):
    target = (4 if four else 2) if input_slots is None else input_slots
    require(input_slots is None or (fixed and not four and type(target) is int and target in FIXED_GEOMETRY),
            'unsupported fixed input depth')
    require(not (fixed and burst) and (not four or fixed) and len(data)==HEADER and
            (data[:8] in STEP_FILES if burst else FIXED_FILES.get(data[:8])==target if fixed else
             data[:8]==b'SD200J01'),'file type')
    length,=struct.unpack_from('<Q',data,8)
    payload=data[48:48+length]
    require(0<length<=HEADER-48 and sha256(payload).digest()==data[16:48] and
            not any(data[48+length:]),'header size, digest or padding')
    obj=json.loads(payload)
    require(type(obj) is dict and set(obj)=={'source','summaries'} and
            type(obj['summaries']) is list and len(obj['summaries'])==2 and
            canonical(obj)==payload,'canonical header')
    if fixed:
        words,minimum,_,_=FIXED_GEOMETRY[target]
        for name in ('a','b'):
            card=obj['source'][name]
            require(type(card['words']) is list and len(card['words'])==words and
                    card['words'][11]==target and card['table']['version']>=minimum,
                    'fixed input count does not match file signature')
    if burst:
        count=STEP_FILES[data[:8]]
        for name in ('a','b'):
            words=obj['source'][name]['words']
            require(type(words) is list and len(words)==92+17*count and words[11]==count,
                    'step count does not match file signature')
    return obj


def receiver(y,rid):
    s,v,t,u=(y[i:i+16] for i in (16,32,48,64))
    history=[p&255 for word in t[10:14] for p in pair(word) if p]
    reads,writes=pair(v[2])
    burst=dict(card='B',registryID=rid,path=s,control=v,trace=t,times=u,history=history,
               registerReads=reads,registerWrites=writes,elapsedUS=v[3],
               verified=True,source=False,busMasterRequested=True)
    verify_burst(burst,'B',rid,True,True,True)
    require(v[8]==v[10]==0,'expected empty stopped slots')
    master,events=event_payload(y[96:],routed=True)
    require(s[8]<=y[141]<=s[9] and u[11]<=y[142]<=u[12] and
            u[12]-u[11]>=master and u[7]-u[1]<350000,'B event master bracket')
    positions=[]
    for i in range(2):
        start,ref,same,end=(events[k][i] for k in (2,3,7,4))
        dt=ref-start
        cursor=pair(s[14+i])[0]
        require(ref==same and 160000<=dt<=16*SLOT//64 and
                170001<=end-dt<=170009 and
                (not i or start>=events[3][0]+170001),'B reference time')
        require(cursor%8==0 and 64<=cursor<64*end and cursor-64<=64*dt,
                'B cursor outside written interval')
        positions.append(((dt*8-PRE)*8,end*64))
    spacing=events[3][1]-events[3][0]
    require(u[6]>=u[2] and (max(0,u[6]-u[2]-1)*625)//4<=spacing<=((u[7]-u[1]+1)*625+3)//4,
            'B interval outside observed waits')
    return positions,events[3],master


def handshake(x,y,a_master):
    s,t=y[16:32],y[64:80]
    require(0<x[141]<=x[16]<=x[17]<=x[18]<=x[19]<x[20]<=x[21]<=x[22]<=x[23]<=x[24]<=x[142]<=x[25]
            and x[18]-x[17]<32000 and x[22]-x[21]<32000 and x[23]-x[16]<350000 and
            a_master<=x[25]-x[24]<50000 and 1<=x[26]<=160 and 1<=x[27]<=160 and
            x[28] in (0,0x2322) and x[29:32]==[0,0x640148,1],'A driver handoff')
    require(x[17]<=s[8]<=t[0]<=x[18] and x[19]<=t[2]<=t[7]<=x[20] and
            x[21]<=t[14]<=t[11]<=t[12]<=s[12]<=x[22] and t[7]<=t[13],
            'B must be armed before A drives and finish DMA while A is released')


def listener_front(x,y,data,front,version,*,expired=False,front_at=80):
    require(front_at==80 or (version>=264 and front_at in (88,104) and
            len(x)==len(y)==(228 if front_at==88 else 364)), 'listener header layout')
    key,marker=pair(y[front_at])
    paths=unpack_sweep(key&65535,version)
    mixed=paths[0]!=paths[1]
    mv,band=paths[0]
    if mixed:
        require(version>=153 and front.get('sweepKey')==key&65535 and
                paths==tuple(zip(front['rangesMV'],front['filtersMHz'])),'different listener profiles')
    else:
        require((mv,band)==(front['rangeMV'],front['filterMHz']),'wrong listener range')
    if __package__:
        from .verify_manual import offset_steps,centers,held_latch
    else:
        from verify_manual import offset_steps,centers,held_latch
    window = (x[0]>>57)&3
    def matches_input(depth, size, oldest, base, limit):
        if version < oldest or len(x)!=size or len(y)!=size:
            return False
        if window:
            if window>2 or version<272:
                return False
            limit = {2:4, 4:4, 8:2+window, 16:1+window}[depth]
        key = (x[0]>>32)-(window<<25)
        return any(key in (base+(k<<8)+(h<<16), base+1+(k<<8)+(h<<16))
                   for k in range(4 if version>=165 else 1)
                   for h in range(limit+1 if version>=178 else 1))
    fixed_marker=next((spec[2] for depth,spec in FIXED_GEOMETRY.items()
                       if matches_input(depth,*spec)),None)
    natural=fixed_marker is not None
    extended=bool(key>>16)
    require(marker==0x5160b127 and (not mixed or natural) and
            (not extended or (version>=145 and natural)) and (not natural or y[12]==key),
            'wrong listener preset')
    steps=offset_steps(key,version)
    term,ac=divmod(key>>24,4)
    loads=(term&1)+(term>>1)
    words={50:0x10111f56dc,100:0x10031f56dc,200:0x8091f56dc,500:0x4111f56dc,1000:0x4031f56dc,
           2000:0x8091f56de,5000:0x4111f56de,10000:0x4031f56de,
           20000:0x8091fd6dd,50000:0x4111fd6dd}
    low={50:0x10101fd6dd,100:0x10021fd6dd,200:0x8081fd6dd,500:0x4101fd6dd,
         1000:0x4021fd6dd,2000:0x4201fd6dd,5000:0x4021fd6dd}
    filter_bits={20:0x40000000,175:0x80000000,300:0}[band]
    require(y[front_at+15]==(words[mv]|filter_bits),'wrong conditioner')
    offsets,caps,count,delay=centers(data,mv,band,steps,mask=ac,term=term,other=paths[1] if mixed else None)
    require(offsets==list(pair(y[front_at+1])) and caps==list(pair(y[front_at+2])),'wrong listener DACs or compensation')
    enter_min=20500+1000*loads
    leave_min=10000+1000*loads
    for i,(dac,cap) in enumerate(zip(offsets,caps)):
        input_mv,input_band=paths[i]
        loaded=bool(term&(1<<i))
        if natural:
            word=(low if loaded else words)[input_mv]|{20:0x40000000,175:0x80000000,300:0}[input_band]
            require(y[73+i]==(word if extended or mixed else 0),'incorrect B conditioner command')
        require(loaded or cap==front['compensationCodes'][i],'listener cap differs from preflight')
        settle=30000*(dac!=32768)+10000*(cap!=0)
        interval=2650+settle if loaded else transition_us(input_mv,settle)
        enter_min+=interval
        leave_min+=interval-(600 if term and ac&(1<<i) else 0)
    before_arm=(held_latch(mv,ac,term,other=paths[1][0])<<16)|(count+4+loads)
    commands,writes=pair(y[front_at+3])
    before,polls=pair(y[front_at+4])
    setup,release=pair(y[front_at+5])
    spent,checks=pair(y[front_at+6])
    old,final=pair(y[front_at+7])
    if version>=173 and term:
        require(old>>16==(0xc03^term) and final>>16==0xc03,'listener termination checks')
        old,final=old&65535,final&65535
    require(count==commands and writes==2*count+4+2*loads and before==before_arm and 2*count<=polls<=(min(256*count,3072-60) if version>=128 else 256) and
            checks==3 and enter_min<=setup<160000 and leave_min<=release<150000 and
            spent==delay==enter_min+leave_min and old==final==pair(y[49])[0]==pair(y[50])[0] and old in (0,2),
            'invalid listener hardware accounting')
    start,ready,enter,park,leave,end=y[front_at+8:front_at+14]
    stop=x[23] if expired else x[25]
    require(not expired or (version>=143 and natural and ((x[0]>>32)&255)==((fixed_marker+1)&255) and not x[24] and not x[25]),
            'unexpected expiry context')
    require(0<start<=ready<=x[17]<=enter<=y[24] and y[28]<=park<=x[22]<=stop<=leave<=end and
            setup<=ready-start<180000 and enter-ready<450000 and leave-park<450000 and
            release<=end-leave<160000 and all(1<=n<=2250 for n in pair(y[front_at+14])),
            'listener hold window overlaps a DMA or trigger transition')
    extra=dict(listenerKey=key,relayWords=y[73:75],latchProof=before>>16) if extended or mixed else {}
    if mixed:
        extra.update(rangesMV=front['rangesMV'],bandsMHz=front['filtersMHz'])
    return dict(**extra,rangeMV=mv,bandMHz=band,offsetDAC=offsets,compensation=caps,checks=checks,
                commands=commands,writes=writes,setupUS=setup,releaseUS=release,restored=True)
def validate_header(doc,fixture):
    src=doc['source']
    require(type(src) is dict and set(src)==({'a','b','source'} if fixture else {'a','b','source','bindings'})
            and src['source']==('fixture' if fixture else 'directDMA'),'paired data source')
    cards=[src[k] for k in 'ab']
    tables,ids,fronts=[],[],[]
    for i,c in enumerate(cards):
        name='AB'[i]
        require(type(c) is dict and set(c)==({'table','front','words'} if fixture else
                {'table','front','words','trim'}),'unexpected card fields')
        w,table=c['words'],c['table']
        rid,ver=table['registryID'],table['version']
        require(type(ver) is int and 106<=ver<=306 and
                type(w) is list and len(w)==144 and all(type(n) is int and 0<=n<1<<64 for n in w),
                name+' bootstrap')
        api=0x51600000+ver-5
        tag=(0x5160f102<<32)|api
        require(w[1]>0 and hex(w[1])==rid and w[:16]==[tag,w[1],i+2,144,SLOT,160000,170001,
                PRE,1359936,106,1,0,0,0,0,0] and not any(w[(96 if ver>=127 else 80) if i else 93:96]),name+' fixed configuration')
        raw=validate(table,name,rid,ver)
        if not fixture:
            verify_trim(c['trim'],raw,name,rid,ver)
        front,_=validate_report(c['front'],'front-'+name.lower(),raw,rid,ver)
        require(ver>=127 or (front['rangeMV']==1000 and front['filterMHz']==20),name+' paired range')
        fronts.append(front)
        tables.append(raw)
        ids.append(w[1])
    a,b=cards
    x,y=a['words'],b['words']
    require(ids[0]!=ids[1] and y[0]==x[0],'duplicate card or mixed API')
    payload=struct.pack('<45Q',*x[48:93])
    edge=dict(test='edge',card='A',registryID=hex(ids[0]),tableSHA256=sha256(tables[0]).hexdigest(),
              meta=x[32:48],payload=base64.b64encode(payload).decode(),sha256=sha256(payload).hexdigest(),passed=True)
    sender=dict(source=src['source'],table=a['table'],front=a['front'],edge=edge,events=x[96:],
                round=dict(number=1,previousReference=0,initialRecords=0))
    if not fixture:
        sender.update(bindings=src['bindings'],trim=a['trim'])
    _,name,_,_,left,trial=validate_source(dict(source=sender,summary=doc['summaries'][0]),fixture)
    key=trial['triggerChoice']
    require(name=='A' and trial['rangeMV']==fronts[0]['rangeMV'] and 1<=key<=68 and
            (ver>=120 or key==33),'invalid shared analog reference')
    master,events=event_payload(x[96:])
    right,refs,other=receiver(y,hex(ids[1]))
    handshake(x,y,master)
    interval_a=events[3][1]-events[3][0]
    interval_b=refs[1]-refs[0]
    delta=interval_b-interval_a
    require(abs(delta)<=1,'reference separation')
    evidence=dict(version=ver,fixture=fixture,sharedTrigger=True,triggerInput='A'+str(trial['channel']),
                  rising=trial['rising'],levelMV=trial['levelMV'],backplane='PXI_Trig0',externalInputs=False,calibrated=False,
                  physicalChannelsVerified=False,timebaseVerified=False,relativeDelayVerified=False,
                  referenceTicks=[events[3],refs],spacingTicks=[interval_a,interval_b],
                  intervalDeltaTicks=delta,firstGroups=[[v//8 for v,_ in part] for part in (left,right)],
                  equalSpacing=not delta,transferOrder=['B','A'],eventMasterUS=[master,other],
                  masterWindowsUS=[[x[24],x[25]],[y[75],y[76]]],
                  tableSHA256=[sha256(t).hexdigest() for t in tables])
    if ver>=120:
        evidence.update(triggerChoice=key)
    if ver>=127:
        evidence['listenerFront']=listener_front(x,y,tables[1],fronts[1],ver)
        evidence['frontPresets']=[pack_preset(row['rangeMV'],row['filterMHz'],ver) for row in fronts]
    return evidence,tag,ids,(left,right)


def verify(file,fixture=False,*,retain=None):
    raw=file.read(HEADER)
    burst=raw[:8] in STEP_FILES
    doc=header(raw,burst=burst)
    if burst:
        if __package__:
            from .verify_joint_burst import validate_header as stepped_header
        else:
            from verify_joint_burst import validate_header as stepped_header
        result,tag,ids,positions=stepped_header(doc,fixture,listener_front,STEP_FILES[raw[:8]])
    else:
        result,tag,ids,positions=validate_header(doc,fixture)
    reports=[]
    sections=[] if retain is not None else None
    for i,summary in enumerate(doc['summaries']):
        channel,rising,choice=(2,True,0) if i else (int(result['triggerInput'][1]),result['rising'],
                                                  result.get('triggerChoice',33))
        reports.append(read_pages(file,summary,tag,ids[i],positions[i],channel,rising,choice,
                                  (0,0,0),retain=sections,periodic=i if result.get("pfi1Gates") else None))
    require(not file.read(1),'trailing bytes')
    result['summaries']=reports
    result['registryIDs']=[hex(n) for n in ids]
    if retain is not None:
        retain.extend(sections)
    return result



def receipt_path(receipt,version,digests,local=False):
    token=receipt['sessionID']
    path=Path(receipt['file'])
    require(type(token) is str and str(UUID(token)).upper()==token and UUID(token).version==4,
            'paired session id')
    require(path.is_absolute() and '..' not in path.parts and len(path.parts)>=7 and
            path.parts[-6:]==('Library','Application Support','ScopeDesk','SD200',token,'AB.pxjoint'),
            'paired capture path')
    if local:
        base=(Path.home()/'Library/Application Support/ScopeDesk/SD200').resolve(strict=True)
        require(path==base/token/'AB.pxjoint' and path.parent.stat().st_uid==os.getuid() and
                path.parent.stat().st_mode&0o077==0,'wrong private session directory')
    delta=receipt['intervalDeltaTicks']
    require(type(delta) is int and abs(delta)<=1,'invalid signed interval difference')
    key=receipt['triggerChoice']
    require(type(key) is int and 1<=key<=68 and (version>=120 or key==33),'invalid signed choice')
    expected=dict(applicationVersion=version,transport='inProcess',action='joint',card='AB',
                  sessionID=token,file=str(path),sections=['AB1','AB2'],pagesPerSection=22,
                  referencePage=11,groupsPerSection=2639936,tableSHA256=digests[0],
                  receiverTableSHA256=digests[1],triggerChoice=key,intervalDeltaTicks=delta)
    if receipt.get('action') in ('joint-burst','joint-series'):
        rows=receipt.get('intervals')
        sections=receipt.get('sections')
        require(type(sections) is list and len(sections) in (4,8,16), 'paired section count')
        count=len(sections)
        require(version>=(200 if count==4 else 264) and (version>=256 or key==33) and
                type(rows) is list and len(rows)==count*(count-1)//2,'step receipt context')
        refs=[[0],[0]]
        for end in range(1,count):
            j=end*(end-1)//2
            row=rows[j]
            require(type(row) is dict and all(type(row.get(k)) is int and 0<row[k]<1<<61
                    for k in ('ticksA','ticksB')),'invalid first-to-record interval')
            for r,k in zip(refs,('ticksA','ticksB')):
                r.append(row[k])
        if __package__:
            from .verify_joint_burst import intervals
        else:
            from verify_joint_burst import intervals
        require(refs[1][-1]-refs[0][-1]==delta,'wrong final interval difference')
        expected.update(action=receipt['action'],sections=['AB'+str(i+1) for i in range(count)],intervals=intervals(refs))
        if receipt['action']=='joint-series':
            group=receipt.get('jointPass')
            require(version>=275 and count==4 and type(group) is int and 1<=group<=(7 if version>=294 and key==34 else 4),'wrong joint series pass')
            expected['jointPass']=group
    require(canonical(receipt)==canonical(expected),'incorrect paired receipt')
    return path


def registry(index,reads,key=None,preset=None,version=None,*,burst=False,steps=4):
    require(type(steps) is int and (steps==4 or (burst and steps in (8,16) and
            type(version) is int and version>=264)), 'publication depth')
    fields=dict(JointSource=int(not index),JointStage=9 if index else 10,JointPhase=4,
                JointFailure=0,JointControl=0,JointReadFailure=0,JointEventFailure=0,
                JointEventBytes=64 if index else 80,JointTags=0x9c if index else 0xbc,
                JointRestored=1,JointRetained=0,JointPages=106,JointFrames=1378,
                JointTransfers=reads,JointReady=1)
    if key is not None:
        require(type(key) is int and 1<=key<=68,'invalid joint request')
        fields.update(JointChoice=0 if index else key)
    if preset is not None:
        require(type(version) is int and version>=127,'missing or unsupported listener version')
        unpack_preset(preset,version)
        fields.update(JointPreset=preset)
    if burst:
        require(version is not None and version>=200 and key is not None and (version>=256 or key==33)
                and (preset==1000 or (version>=295 and preset==0x83e8 and steps==4 and key==34))
                and index in (0,1) and type(reads) is int and 689*steps<=reads<=692*steps,'shared step publication')
        fields.update(JointBurstCount=steps,JointPages=53*steps,JointFrames=689*steps,JointEventBytes=(32 if index else 40)*steps)
    return fields


def check_record(p,receipt,raw):
    """Compare each card's saved acquisition against its own prepared instance."""
    version=p.version
    digests=[p.read(n+'-front')['tableSHA256'] for n in 'AB']
    receipt_path(receipt,version,digests)
    burst=receipt['action'] in ('joint-burst','joint-series')
    steps=len(receipt['sections']) if burst else 4
    doc=header(raw[:HEADER],burst=burst)['source']
    info=verify(io.BytesIO(raw))
    bindings=p.log('prepared')['bindings']
    require(info['version']==version and info['registryIDs']==p.ids and
            doc['bindings']==[hex(bindings[k]) for k in 'AB'] and
            info.get('jointPass')==receipt.get('jointPass') and
            info.get('triggerChoice',33)==receipt['triggerChoice'] and
            info.get('intervals')==receipt.get('intervals') and
            info['tableSHA256']==digests and info['intervalDeltaTicks']==receipt['intervalDeltaTicks'],
            'stale paired capture')
    for i,name in enumerate('AB'):
        card=doc[name.lower()]
        for field,key in [('table','calibration'),('trim','adc-trim'),('front','front')]:
            require(canonical(card[field])==canonical(p.read(name+'-'+key)),name+' cache mismatch')
        preset=info['frontPresets'][i] if version>=127 else None
        fields=registry(i,info['summaries'][i]['physicalReads'],info.get('triggerChoice'),preset,version,burst=burst,steps=steps)
        prior=p.last[name]
        if 'jointPass' in info:
            group=info['jointPass']
            previous=info['previousReferenceTicks'][i]
            if group>1:
                require(prior.get('JointPass')==group-1 and prior.get('JointLast')==previous and
                        prior.get('JointReady')==prior.get('JointArchived')==1 and prior.get('JointPhase')==4 and
                        prior.get('JointRetained')==0 and prior.get('JointRestored')==1 and prior.get('Recheck')==2,
                        name+' stale or uncommitted prior group')
                prior={k:v for k,v in prior.items() if not k.startswith('Joint')}
            refs=info['referenceTicks'][i]
            fields.update(JointPass=group,JointPrevious=previous,JointFirst=refs[0],JointLast=refs[-1],JointArchived=1)
        require(not any(k.startswith(('Joint','Fast','Edge')) for k in prior),'prior acquisition')
        p.last[name]=dict(prior,**fields)
    return info


def verify_binding(root,version=106,*,final=True,collect=False):
    """Match this file against the two pre-arm caches and the same two services."""
    if __package__:
        from .collect_desk import read_record
        from .verify_calibration import NativePair, final_checks
        from .verify_analog import verify_binding as trials, verify_desk_front
    else:
        from collect_desk import read_record
        from verify_calibration import NativePair, final_checks
        from verify_analog import verify_binding as trials, verify_desk_front
    require(106<=version<=306 and not (final and collect),'unsupported paired session')
    p=NativePair(version,Path(root))
    result=trials(root,version,'front-b',pair=p)
    result['frontResponses']=verify_desk_front(p,result)
    if version==106:
        # The CLI exited at preflight. Preserve the empty receipt and require
        # both registry readers to agree with the verified pre-arm state.
        require(final and not collect and p.path('AB-desk').read_bytes()==b'' and
                not p.path('AB','.pxjoint').exists() and not p.path('live').exists() and
                not p.path('both').exists(),'unexpected v106 output')
        stop=p.read('AB-stop')
        check(stop,'preflight',result=1,command='desk-acquire-disconnected joint',
              stderr='PXIeHost: \u9a71\u52a8\u8c03\u7528\u5931\u8d25 (IOKit 0xE00002D5)',reportedBy='coordinator')
        for n in 'AB':
            require(not any(k.startswith(('Joint','Fast','Edge')) for k in p.last[n]),
                    'unexpected capture state')
            check(p.last[n],n,PCICommand=0,TrimReady=1,AnalogReady=1,AnalogRangeMV=1000,Recheck=2)
        p.snapshot('joint',aligned=True)
        result['independentSnapshots']+=1
        result.update(pairedPreflight=dict(exitStatus=1,ioReturn='0xe00002d5',
                      unchanged=True,receiptBytes=0,verifiedRecords=0),analogFullRate=False)
        return result
    if version==107:
        require(final and not collect and not p.path('AB-desk').read_bytes() and
                not p.path('AB','.pxjoint').exists() and not p.path('live').exists() and
                not p.path('both').exists(),'unexpected v107 output')
        check(p.read('AB-stop'),'handoff',result=1,command='desk-acquire-disconnected joint',
              stderr='PXIeHost: \u53cc\u5361\u6a21\u62df\u89e6\u53d1\u8bb0\u5f55\u6216\u4ea4\u63a5\u65f6\u5e8f\u4e0d\u7b26',reportedBy='coordinator')
        for i,n in enumerate('AB'):
            require(not any(k.startswith(('Joint','Fast','Edge')) for k in p.last[n]),
                    'unexpected prior capture state')
            check(p.last[n],n,PCICommand=0,TrimReady=1,AnalogReady=1,AnalogRangeMV=1000,Recheck=2)
            fields=registry(i,0 if i else 1378)
            if i:
                fields.update(JointReady=0,JointPhase=2,JointPages=0,JointFrames=0)
            p.last[n]=dict(p.last[n],**fields)
        p.snapshot('joint',aligned=True)
        result['independentSnapshots']+=1
        result.update(pairedHandoff=dict(exitStatus=1,receiptBytes=0,verifiedRecords=0,
                      registry={n:{k:v for k,v in p.last[n].items() if k.startswith('Joint')} for n in 'AB'}),
                      analogTestBusMaster=True,analogWaveformDMA=True,analogFullRate=True)
        return result
    receipt=p.read('AB-desk')
    digests=[p.read(n+'-front')['tableSHA256'] for n in 'AB']
    source=receipt_path(receipt,version,digests,local=collect)
    destination=p.path('AB','.pxjoint')
    burst=receipt['action'] in ('joint-burst','joint-series')
    steps=len(receipt['sections']) if burst else 4
    raw=read_record(source if collect else destination,True,paired=True,burst=burst,steps=steps)
    info=check_record(p,receipt,raw)
    p.snapshot('joint',aligned=True)
    result['independentSnapshots']+=1
    info['scopeDesk']=dict(fileSHA256=sha256(raw).hexdigest(),bytes=len(raw),
                           transport='inProcess',sections=steps if burst else 2,pagesPerSection=22,referencePage=11)
    result.update(pairedAnalog=info,analogTestBusMaster=True,analogWaveformDMA=True,analogFullRate=True)
    if collect:
        # The signed app keeps its own hard-link publication. Preserve a
        # separate copy only after all checks, never over a previous one.
        with destination.open('xb') as out:
            os.fchmod(out.fileno(),0o600)
            out.write(raw)
    return final_checks(p,result) if final else result


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('path',type=Path)
    parser.add_argument('--fixture',action='store_true')
    parser.add_argument('--version',type=int,help='verify a live session archive directory')
    parser.add_argument('--through-joint',action='store_true',help='before the final ID rechecks')
    parser.add_argument('--collect',action='store_true',help='import the local file from its signed host receipt')
    args=parser.parse_args()
    if (args.version is not None and args.fixture) or (args.version is None and (args.through_joint or args.collect)):
        parser.error('choose either one capture or a session directory with --version')
    try:
        if args.version is None:
            with args.path.open('rb') as data:
                result=verify(data,args.fixture)
        else:
            result=verify_binding(args.path,args.version,final=not(args.collect or args.through_joint),collect=args.collect)
        print(json.dumps(result,indent=2))
    except (ValueError,TypeError,KeyError,IndexError,OSError,struct.error,OverflowError,RecursionError) as err:
        sys.exit('Invalid paired acquisition: '+str(err))
