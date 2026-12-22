"""Check a fixed-offset 5160 capture with two, four, eight or sixteen local references."""
import argparse
from hashlib import sha256
import json
from io import BytesIO
import os
from pathlib import Path
import struct
from uuid import UUID

if __package__:
    from . import verify_buffer_pages as large
    from .verify_analog import unpack_sweep
    from .verify_sense import identical, trials, verify_desk_front, positions, Key, HIGH_Z, DC, cap_offset, transition_us
    from .verify_calibration import NativePair, final_checks, require, validate
    from .verify_full_analog import HEADER, PAGE, SLOT, PRE, read_pages, event_payload
    from .verify_input import centered_header
else:
    import verify_buffer_pages as large
    from verify_analog import unpack_sweep
    from verify_sense import identical, trials, verify_desk_front, positions, Key, HIGH_Z, DC, cap_offset, transition_us
    from verify_calibration import NativePair, final_checks, require, validate
    from verify_full_analog import HEADER, PAGE, SLOT, PRE, read_pages, event_payload
    from verify_input import centered_header


def offset_steps(key,version):
    require(type(key) is int and 0<key<=0xffffffff and type(version) is int and
            version>=116,'fixed position key')
    load,tag=divmod(key>>16,256)
    term,ac=divmod(load,4)
    require(term<=3 and (not term or version>=140),'unsupported input impedance')
    require(ac<=3 and (not ac or version>=138),'unsupported input coupling')
    if not tag:
        return (0,0)
    require(version>=123 and 128<=tag<=208 and tag!=168,'fixed position selector')
    a,b=divmod(tag-128,9)
    return a-4,b-4


def held_row(i,mv,band,mask,term):
    if term & (1<<i):
        return 50,10045 if mask & (1<<i) else DC,500 if band==300 else band
    # High impedance AC and DC share the same numeric calibration rows.
    return HIGH_Z,DC,band


def held_latch(span,mask,term,*,other=None):
    if term:
        def state(i):
            value=0 if mask&(1<<i) else 2
            if (other if i and other is not None else span)>=2000 and term&(1<<i):
                value+=1
            return value<<(2*i)
        left,right=state(0),state(1)
        latch=0x8000+(term<<12)+(right<<8)+((left+right)<<4)+left
    else:
        latch=(0,0x1880,0x1022,0x1000)[mask]
    return latch


def centers(data,mv,band,steps=(0,0),*,mask=0,term=0,other=None):
    require(type(mask) is int and type(term) is int and 0<=mask<=3 and 0<=term<=3,'manual input selection')
    paths=((mv,band),other if other is not None else (mv,band))
    require(len(steps)==2 and all(type(k) is int and -4<=k<=4 for k in steps),'fixed offsets')
    rows,controls=positions()
    commands,delay=12,30500
    offsets,caps=[],[]
    for i,(mv,band) in enumerate(paths):
        factor=mv/1000
        require(not term&(1<<i) or mv in (50,100,200,500,1000,2000,5000),'invalid loaded range')
        ohms,coupling,bw=held_row(i,mv,band,mask,term)
        loaded=ohms==50
        require(not loaded or mv!=5000 or steps[i]==0,'5 Vpp termination requires zero offset')
        def adc(k,kind='f'):
            return struct.unpack_from('<'+kind,data,rows[Key(k,i,4,ohms,coupling,bw,mv)])[0]
        key=(114,tuple(sorted({0xb0:2*i,0x40:float(ohms),0x58:factor}.items())))
        slope=struct.unpack_from('<f',data,controls[key])[0]
        mid,span,zero=adc(11,'I'),adc(12),adc(13)
        cap=struct.unpack_from('<I',data,700+12*i if loaded else cap_offset(mv,i))[0]
        require(32<=slope<=2e6 and 8192<=mid<=57344 and cap<=65535 and
                (factor<=span<=1.5*factor if loaded else 0.75*factor<=span<=1.25*factor)
                and abs(zero)<=factor,'front-end table')
        center=int(mid+zero*slope+0.5)
        require(24576<=center<=40960 and abs(zero+(mid-center)/slope)<=0.001*factor,'invalid center')
        requested=factor*steps[i]/32
        held=int(mid+(zero-requested)*slope+0.5)
        require(8192<=held<=57344 and abs(zero+(mid-held)/slope-requested)<=0.001*factor and
                (not steps[i] or (center-held)*steps[i]>0),'offset calibration')
        offsets.append(held)
        caps.append(cap)
        wait=30000*(held!=32768)+10000*(cap!=0)
        delay+=2*(2650+wait if loaded else transition_us(mv,wait))
        if loaded:
            commands+=4
            delay+=2000
        if term and mask & (1<<i):
            delay-=600
        commands+=2*((held!=32768)+(cap!=0))
    return offsets,caps,commands,delay


def return_change(data,name,version,span,band,key,latency):
    if __package__:
        from .verify_analog import coefficients
    else:
        from verify_analog import coefficients
    i='AB'.index(name)
    require(version>=119 and span==2000 and band==20 and key==2000+65536*(i+1)
            and 1<=latency<=500,'return selection or latch time')
    rows,controls=positions()
    def adc(n,kind='f'):
        return struct.unpack_from('<'+kind,data,rows[Key(n,i,4,HIGH_Z,DC,20,2000)])[0]
    total,origin,mid=adc(12),adc(13),adc(11,'I')
    slope=struct.unpack_from('<f',data,controls[114,tuple(sorted({0xb0:i*2,0x40:1e6,0x58:2.}.items()))])[0]
    scale=coefficients(data,i,bool(i),level_mv=20 if i else -20,step_scale=True,
                       version=version,range_mv=span,width_mv=90,band=band)
    dac=[]
    values=[]
    for value in [0.,-.055 if i else .055,.050 if i else -.050]:
        code=int(mid+(origin-value)*slope+.5)
        measured=origin+(mid-code)/slope
        require(24576<=code<=40960 and code!=32768 and abs(measured-value)<=.002,'return DAC or residue')
        dac.append(code)
        values.append(measured)
    require(dac[1]>dac[0]>dac[2] if i else dac[1]<dac[0]<dac[2],'return direction')
    return dict(input=i,initialDAC=dac[1],finalDAC=dac[2],latchUS=latency,
                expectedDeltaCodes=(values[1]-values[2])/(total/1024),
                lowCode=(scale['lowMV']/1000-values[0])/(total/1024),
                highCode=(scale['highMV']/1000-values[0])/(total/1024))


def equal_report(expected,actual):
    if 'change' not in expected:
        return identical(expected,actual)
    x,y=expected['change'],actual.get('change',{})
    if type(y) is not dict or set(x)!=set(y):
        return False
    for k,v in x.items():
        if type(v) is int:
            if type(y[k]) is not int or v!=y[k]:
                return False
        elif type(y[k]) not in (int,float) or not abs(y[k]-v)<=1e-10:
            return False
    return identical(expected,dict(actual,change=x))


def decode(words, data, name, rid, version, span, transfers, *, band, step=False,other=None):
    require(name in ('A','B') and type(rid) is str and 0<int(rid,16)<1<<64 and
            rid==hex(int(rid,16)) and type(version) is int and version>=(119 if step else 116) and
            type(transfers) is int and type(words) is list and len(words)==16 and
            all(type(x) is int and 0<=x<1<<64 for x in words),'manual receipt type')
    a=[x&0xffffffff for x in words]
    b=[x>>32 for x in words]
    depth={0x5160f107:2,0x5160b104:4,0x5160b108:8,0x5160b110:16}.get(b[0])
    buffer=not step and large.selected(version,a[2],depth)
    require(depth and (depth==2 or (version>=(197 if depth==16 else 182) and not step))
            and (large.counts(depth,transfers,version) if buffer else 689*depth<=transfers<=692*depth),'local record depth or reads')
    deadline=20000 if depth==2 else 80000 if depth==16 else 40000
    positions_requested=(0,0) if step else offset_steps(a[2],version)
    if other is not None:
        require(not step and version>=151 and other!=(span,band),'invalid split local request')
    if not step:
        require(unpack_sweep(a[2]&65535,version)==((span,band),other or (span,band)),'manual preset')
    term,mask=divmod(a[2]>>24,4)
    require(not step or not (term or mask),'invalid return selector')
    offsets,caps,n,delay=centers(data,span,band,positions_requested,mask=mask,term=term,other=other)
    loads=(term&1)+(term>>1)
    polls,done=a[7],a[10]
    number=(b[10]>>8)+1 if depth==2 else 1
    require(1<=number<=4 and (number==1 or (version>=133 and not step and a[9]==0x3c076)),
            'local acquisition ordinal')
    changes={}
    # Bits 48..63 contain the issued latch history on AC captures.
    # Check independently of the request, including the all-zero AC pair.
    latch=held_latch(span,mask,term,other=other[0] if other else None)
    programmed=offsets
    load=term if version>=171 else 0
    latency=extra=0
    if step:
        latency=b[9]>>8
        change=return_change(data,name,version,span,band,a[2],latency)
        programmed=[change['initialDAC'],change['finalDAC']]
        extra=30000
        changes['change']=change
    require(a[0]==0x51600000+version-5 and words[1]==int(rid,16) and
            b[2]==programmed[0]+(programmed[1]<<16) and a[3]==caps[0]+(caps[1]<<16) and
            b[3]==n+6*step and a[4]==2*n+4+2*loads+14*step and b[4]==delay+extra*2 and a[5]==0x7fff and b[5]==(latch<<16)+n+4+loads+7*step and
            delay+extra+done<=a[6]<=400000 and b[6]==(0xc03^load),'centered settings or restore')
    mask,first=divmod(a[8],65536)
    require((not mask or (version>=219 and depth==16 and mask<=0x7fff)) and
            bool(mask)==bool(b[7]&0x4000),'unexpected state 14 slot mask')
    require(3*depth+bin(mask).count('1')<=polls<=(112 if depth==2 else 32*depth+64)
            and first in (3,5) and b[7]&(1<<first) and not b[7]&~0x4468 and
            b[7]&0x420==0x420 and b[7]&0x48 and b[8] in ((3,) if version>=128 else (2,0x18000,0x3c076,0x3c077)) and
            a[9] in (2,0x4000,0x3c076,0x3c077) and b[9]==(0x22+depth if version>=128 else 4)+256*(0xc03 if load else latency) and
            a[15]<deadline and a[15]+extra+latency<=done and a[15]<done<deadline+extra and
            done>=1000*depth+extra and (depth!=16 or 157*done+512>=16*330001) and
            b[10]==(((1<<depth)-1)<<2 | (number-1)<<8) and polls<=a[11]<=3072 and a[4]+2*polls<=b[11]<=1872,
            'manual controller')
    for j in range(12,16):
        require(64<=b[j]<2*SLOT//depth-4096 and b[j]%8==0 and a[j]>0 and
                (j==12 or a[j]>a[j-1]) and
                (j%2==0 or (a[j]>=a[j-1]+1000 and b[j]>b[j-1])),'quiet pair')
    fields=dict(ManualSource=1,InputReady=1,InputPhase=4,InputFailure=0,InputReadFailure=0,
                InputControl=0,InputStage=10,InputKey=a[2],InputRangeMV=span,
                InputRecords=depth,InputPolls=polls,InputObservedUS=done,InputEventBytes=32*depth,
                InputMaster=1,InputRestored=1,InputRetained=0,InputPages=large.pages(depth,version) if buffer else 53*depth,
                InputFrames=large.frames(depth,version) if buffer else 689*depth,
                InputTransfers=transfers)
    if depth!=2:
        fields['InputTarget']=depth
    if version>=133 and not step:
        fields.update(ManualRound=number,ManualReceiver=a[9])
    return dict(card=name,registryID=rid,tableSHA256=sha256(data).hexdigest(),words=words,
                rangeMV=span,bandMHz=band,elapsedUS=done,offsetDAC=offsets,compensation=caps,fields=fields,**changes)


def read_file(file, *, session=None, retain=None, context=None, step=False, readout=None):
    src,summary,table,name,rid,version,data,ids,front,receipt=centered_header(file,b'SD200T01' if step else b'SD200M01')
    if 'sweepKey' in front:
        (mv,band),other=unpack_sweep(front['sweepKey'],version)
    else:
        mv,band,other=front['rangeMV'],front['filterMHz'],None
    config=decode(receipt[:16],data,name,rid,version,mv,summary['physicalReads'],
                  band=band,step=step,other=other)
    elapsed=config['elapsedUS']
    window={'return_us':elapsed} if step else {'counter_us':elapsed+500}
    number=config['fields'].get('ManualRound',1)
    depth=config['fields']['InputRecords']
    offset=12+2*depth
    span=2*SLOT//depth
    for i in range(16,offset):
        raw,us=divmod(receipt[i],1<<32)
        last,before=divmod(receipt[i-1],1<<32)
        require(64<=raw<span-4096 and raw%8==0 and before<us<elapsed and
                (not i%2 or (us>=before+1000 and raw>last)),'quiet slot progress')
    timing=receipt[offset:]
    tail=(0,0,0)
    if number>1:
        require(160000<receipt[56]<1<<61 and receipt[57] in (0x3c076,0x20003c076),
                'invalid previous receiver, record count or reference')
        tail=(number | config['fields']['InputKey']<<32,receipt[56],receipt[57])
        timing[40:42]=[0,0]
    master,events=event_payload(timing,routed=True,records=depth,repeated_local=number>1,
                                load_mask=((receipt[2]>>26)&3) if version>=171 else 0,**window)
    require(1<=master<50000 and master<=receipt[-2]-receipt[-3]<=receipt[6]&0xffffffff,
            'local timing and DMA windows')
    slots=[]
    previous=tail[1]
    for i in range(depth):
        start,ref,stop,duplicate=[events[k][i] for k in (2,3,4,7)]
        ticks=ref-start
        require(0<start<ref==duplicate and (not previous or start>=previous+170001) and
                160000<=ticks<=16*span//64 and 170001<=stop-ticks<=170009 and
                ticks>=(receipt[13+2*i]>>32)//64,'local reference geometry')
        slots.append(((8*ticks-PRE)*8,stop*64))
        previous=ref
    require(previous-events[2][0]+170001<=(elapsed-30000*step)*(157 if depth==16 else 200)+512,'local event freshness')
    if session:
        p,card,report=session
        require(p.version==version and name==card and equal_report(config,report) and
                ids==[hex(p.log('prepared')['bindings'][n]) for n in 'AB'],'wrong board or binding')
        for k,suffix in [('table','calibration'),('trim','adc-trim'),('front','front')]:
            require(identical(src[k],p.read(name+'-'+suffix)),'wrong '+k)
    sections=[] if retain is not None else None
    times=[] if readout is not None else None
    if not step and large.selected(version,config['fields']['InputKey'],depth):
        result,sections,times=large.read_buffer(file,receipt[0]&0xffffffff,int(rid,16),slots,tail)
        require(identical(result,summary),'Buffer summary')
    else:
        result=read_pages(file,summary,receipt[0],int(rid,16),slots,2,False,0,tail,retain=sections,readout=times)
    require(not file.read(1),'trailing bytes')
    if readout is not None:
        readout.extend(times)
    if retain is not None:
        retain.extend(sections)
    if context is not None:
        context.update(data=data,front=front,tableHash=table['sha256'],first=[x[0]//8 for x in slots],
                       name=name,rid=rid,version=version,origin=src['source'])
    history={} if version<133 or step or depth!=2 else dict(round=number,previousReference=tail[1],
                                                 initialRecords=tail[2]>>32 if number>1 else 0)
    return dict(receipt=config,bindings=ids,summary=result,referenceTicks=events[3],**history,
                timebaseVerified=False,physicalChannelsVerified=False,calibrated=False)


def collect_capture(base, target, token, session, expected, *, step=False):
    """Only import one complete ScopeDesk result. No device or live client access."""
    p,name,report=session
    uid=UUID(token)
    require(name in ('A','B') and uid.version==4 and str(uid).upper()==token,'desktop folder')
    folder=base/token
    require(folder.is_dir() and folder.resolve(strict=True)==folder and not target.exists() and
            not target.is_symlink(),'missing folder or existing import')
    for field,want in [('calibration',p.read(name+'-calibration')),('adc-trim',p.read(name+'-adc-trim')),
                       ('front',p.read(name+'-front')),('return' if step else 'manual',report)]:
        q=folder/(name+'-'+field+'.json')
        require(q.is_file() and not q.is_symlink() and 0<q.stat().st_size<1024*1024 and
                identical(json.loads(q.read_bytes()),want),'ScopeDesk '+field)
    source=folder/(name+('.pxreturn' if step else '.pxmanual'))
    depth=report['fields']['InputRecords']
    require(depth in (2,4,8,16) and (not step or depth==2),'import record count')
    pages=large.pages(depth,p.version) if not step and large.selected(p.version,report['fields']['InputKey'],depth) else 53*depth
    size=HEADER+large.body_bytes(pages)
    require(source.is_file() and not source.is_symlink() and source.stat().st_size==size,
            'ScopeDesk local file')
    with source.open('rb') as f:
        payload=f.read(size+1)
    capture=read_file(BytesIO(payload),session=session,step=step)
    require(identical(capture['summary'],expected),'ScopeDesk summary')
    with target.open('xb') as f:
        os.fchmod(f.fileno(),0o600)
        require(f.write(payload)==len(payload),'short copy')
    # The ordinary verifier re-opens this copy and checks the whole recording again.


def verify_116_stop(p,result,through,collect):
    """Only the first A pre-arm stop has this exact set of status words."""
    require(p.version==116 and through in ('manual-a','live') and not collect,'v116 stopped')
    old=p.last['A'].copy()
    require(old.get('TrimReady')==1 and not any(k.startswith(('Sense','Input','Manual')) for k in old),
            'v116 predecessor')
    missing=0xffffffff
    fields=dict(ActiveMux=0,ActiveRX=3,ActiveTX=0,AfterRX=0x3c076,AfterRaw=missing,BeforeRX=2,
                Commands=20,Control=10,ControlAt=0x20b1c,Draining=0,EndCount=missing,
                EventAt=0x26904,EventBytes=0,EventError=28,EventFlags=192,Failure=3,Final=1,
                Flags=0x7c1f,Frames=0,FrontReturned=1,Key=10000,LastAttempt=0,LastFault=0,
                LastPhase=0,LatchedStatus=0,Master=0,MasterUS=0,Observed=0,ObservedUS=0,Pages=0,
                Phase=6,Polls=0,Pulses=0,RangeMV=10000,Raw=missing,ReadFailure=0,Ready=0,
                Records=missing,Restored=0,Retained=0,SerialAtArm=0,SerialWrites=44,Stage=2,
                State=missing,States=0,Status=missing,Transfers=0)
    stop={'Input'+k:v for k,v in fields.items()}
    stop['ManualSource']=1
    empty=p.path('A-manual-desk')
    require(empty.is_file() and not empty.is_symlink() and empty.stat().st_size==0,'unexpected receipt')
    absent=[p.path(n) for n in ('A-manual-cache','A-manual-verified','B-manual-desk','B-manual-cache',
                                'B-manual-verified','manual-b','host-manual-b','desk-manual',
                                'A-recheck-both','B-recheck-both','both','host-both','live','host-live','preflight')]
    for file in absent+[p.path(n,'.pxmanual') for n in 'AB']:
        require(not file.exists() and not file.is_symlink(),'activity after v116 stop')
    p.snapshot('manual-a',changed='A',aligned=True)
    require(identical(p.last['A'],dict(old,**stop)),'different v116 receiver stop')
    result['independentSnapshots']+=1
    result.update(stoppedAt='manual-a',armed=False,referencePulses=0,eventDMA=False,
                  analogWaveformDMA=False,localReference=False,peerAttempted=False,receiverStop=stop)
    return result


def verify_141_stop(p,result,through,collect):
    """Two local references, rejected status, no event or waveform DMA."""
    require(p.version==141 and through in ('manual-a','live') and not collect,'v141 stopped')
    old=p.last['A'].copy()
    require(old.get('TrimReady')==old.get('AnalogReady')==1 and old.get('AnalogRangeMV')==1000 and
            not any(k.startswith(('Sense','Input','Manual')) for k in old),'v141 predecessor')
    missing=0xffffffff
    fields=dict(ActiveMux=0,ActiveRX=3,ActiveTX=0,AfterRX=0x3c076,AfterRaw=missing,BeforeRX=2,
                Commands=24,Control=17,ControlAt=0x201f8,Draining=0,EndCount=missing,
                EventAt=0x22a4,EventBytes=0,EventError=28,EventFlags=192,Failure=3,Final=1,
                Flags=0x7c7f,Frames=0,FrontReturned=1,Key=0x060003e8,LastAttempt=0,LastFault=0,
                LastPhase=0,LatchedStatus=0,Master=0,MasterUS=0,Observed=0xc02,ObservedUS=0,Pages=0,
                Phase=6,Polls=27,Pulses=12,RangeMV=1000,Raw=0,ReadFailure=0,Ready=0,
                Records=2,Restored=0,Retained=0,SerialAtArm=29,SerialWrites=54,Stage=4,
                State=10,States=0x468,Status=0xc02,Transfers=0)
    stop={'Input'+k:v for k,v in fields.items()}
    stop.update(ManualSource=1,ManualRound=1,ManualReceiver=0x3c076)
    empty=p.path('A-manual-desk')
    require(empty.is_file() and not empty.is_symlink() and empty.stat().st_size==0,'unexpected receipt')
    absent=[p.path(n) for n in ('A-manual-cache','A-manual-verified','B-manual-desk','B-manual-cache',
                                'B-manual-verified','manual-b','host-manual-b','desk-manual',
                                'A-recheck-both','B-recheck-both','both','host-both','live','host-live','preflight')]
    for file in absent+[p.path(n,'.pxmanual') for n in 'AB']:
        require(not file.exists() and not file.is_symlink(),'activity after v141 stop')
    require(not any(empty.parent.glob('v141-?-manual-*-desk.json')),'repeat after v141 stop')
    p.snapshot('manual-a',changed='A',aligned=True)
    require(identical(p.last['A'],dict(old,**stop)) and p.last['A']['PCICommand']==0,'different v141 stop')
    result['independentSnapshots']+=1
    result.update(stoppedAt='manual-a',armed=True,referencePulses=2,eventDMA=False,
                  analogWaveformDMA=False,localReference=True,peerAttempted=False,receiverStop=stop)
    return result


def verify_197_stop(p, result, through, collect):
    """One complete 16-slot A file and a rejected observation on B before DMA."""
    require(p.version==197 and through in ('manual-b','live') and not collect,'v197 stopped')
    first=result['manuals']['A']
    require(first['report']['fields']['InputRecords']==16 and first['recording']['pages']==848 and
            first['report']['fields']['InputKey']==0x048d03e8,'v197 first card')
    old=p.last['B'].copy()
    require(old.get('TrimReady')==old.get('AnalogReady')==1 and old.get('AnalogRangeMV')==1000 and
            not any(k.startswith(('Sense','Input','Manual')) for k in old),'v197 predecessor')
    missing=0xffffffff
    # State is the raw latch. Observed is the last register access,
    # the release command 8. Pulses is an issued-command bit mask.
    fields=dict(ActiveMux=0,ActiveRX=3,ActiveTX=0,AfterRX=0x3c076,AfterRaw=missing,BeforeRX=2,
                Commands=24,Control=16,ControlAt=0x20184,Draining=0,EndCount=missing,
                EventAt=0x22a4,EventBytes=0,EventError=28,EventFlags=192,Failure=3,Final=1,
                Flags=0x7c7f,Frames=0,FrontReturned=1,Key=0x08ab03e8,LastAttempt=0,LastFault=0,
                LastPhase=0,LatchedStatus=0,Master=0,MasterUS=0,Observed=8,ObservedUS=0,Pages=0,
                Phase=6,Polls=104,Pulses=0x3fc,RangeMV=1000,Raw=missing,ReadFailure=0,Ready=0,
                Records=missing,Restored=0,Retained=0,SerialAtArm=29,SerialWrites=54,Stage=4,
                State=14,States=0x68,Status=missing,Transfers=0,Target=16,
                ExpectedStatus=0xc01,HeldStatus=missing,ReleasedStatus=0xc03)
    stop={'Input'+k:v for k,v in fields.items()}
    stop.update(ManualSource=1,ManualRound=1,ManualReceiver=0x3c076)
    empty=p.path('B-manual-desk')
    require(empty.is_file() and not empty.is_symlink() and empty.stat().st_size==0,'v197 unexpected receipt')
    absent=[p.path(n) for n in ('B-manual-cache','B-manual-verified','desk-manual',
                                'A-recheck-both','B-recheck-both','both','host-both','live','host-live','preflight')]
    for file in absent+[p.path('B','.pxmanual')]:
        require(not file.exists() and not file.is_symlink(),'activity after v197 stop')
    require(not any(empty.parent.glob('v197-?-manual-*-desk.json')),'repeat after v197 stop')
    p.snapshot('manual-b',changed='B',aligned=True)
    require(identical(p.last['B'],dict(old,**stop)) and p.last['B']['PCICommand']==0,'different v197 stop')
    result['independentSnapshots']+=1
    result.update(stoppedAt='manual-b',analogTestBusMaster=True,analogWaveformDMA=True,analogTrigger=False,
                  receiverStop=stop,stoppedCard='B',stoppedCardPulsesIssued=8,stoppedCardEventDMA=False,
                  stoppedCardWaveformDMA=False,stoppedCardComplete=False)
    return result


def verify_binding(root,version,through='live',*,collect=False,step=False):
    mode='return' if step else 'manual'
    section='returns' if step else 'manuals'
    require(not collect or through!='live','collect one completed card')
    require(type(version) is int and version>=(119 if step else 116),'invalid receiver version')
    p=NativePair(version,Path(root))
    result=trials(root,version,'front-b',pair=p)
    result['frontResponses']=verify_desk_front(p,result)
    if version==141 and not step:
        return verify_141_stop(p,result,through,collect)
    if version==116:
        return verify_116_stop(p,result,through,collect)
    result.update(localReference=True)
    result[section]={}
    seen={}
    used=set()
    bindings=None
    last={}
    rounds=1
    if version>=133 and not step:
        for path in Path(root).glob(f'v{version}-?-manual-*-desk.json'):
            suffix=path.name.split('-')[3]
            require(suffix in ('2','3','4'),'unknown repeat ordinal')
            rounds=max(rounds,int(suffix))
        if rounds>1:
            result['localHistory']={}
    for index in range(2*rounds):
        name='AB'[index%2]
        rid=p.ids[index%2]
        number=index//2+1
        suffix='' if number==1 else '-'+str(number)
        phase=mode+suffix+'-'+name.lower()
        old=p.last[name].copy()
        require(old.get('TrimReady')==1 and old.get('Recheck')==2 and
                not any(k.startswith('Sense') for k in old),'predecessor')
        if number==1:
            require(not any(k.startswith(('Input','Manual')) for k in old),'non-fresh first pair')
        else:
            require(old.get('ManualRound')==number-1 and old.get('ManualReceiver')==0x3c076 and
                    set(last)=={'A','B'} and
                    all('InputTarget' not in row and row.get('ManualReceiver')==0x3c076 and row.get('Recheck')==2
                        for row in p.last.values()),'incomplete prior pair')
        data=validate(p.read(name+'-calibration'),name,rid,p.version)
        if version==197 and name=='B' and not step:
            require(rounds==1,'v197 has only one arm per card')
            return verify_197_stop(p,result,through,collect)
        entry=p.read(name+'-'+mode+suffix+'-desk')
        token=entry['sessionID']
        uid=UUID(token)
        require(set(entry)=={'sessionID','result'} and uid.version==4 and
                str(uid).upper()==token and token not in used,'desktop session')
        used.add(token)
        raw=entry['result']
        report=raw['report']
        wave=raw['recording']
        if 'AnalogSweep' in old:
            (mv,band),other=unpack_sweep(old['AnalogSweep'],p.version)
            require([mv,other[0]]==[old['AnalogRange0MV'],old['AnalogRange1MV']] and
                    [band,other[1]]==[old['AnalogBandwidth0MHz'],old['AnalogBandwidth1MHz']],
                    'manual inputs changed since front-end test')
        else:
            mv,band,other=old['AnalogRangeMV'],old.get('AnalogBandwidthMHz',20),None
        actual=decode(report['words'],data,name,rid,p.version,mv,wave['physicalReads'],
                      band=band,step=step,other=other)
        require(equal_report(actual,report) and actual['fields'].get('ManualRound',1)==number and
                identical(report,p.read(name+'-manual'+suffix+'-cache')),'cache')
        path=Path(root)/f'v{version}-{name}{suffix}.px{mode}'
        p.snapshot(phase,changed=name,aligned=True)
        require(identical(p.last[name],dict(old,**actual['fields'])),'registry transition')
        require(set(raw)=={'recording','report'},'unexpected local result')
        if collect and through==phase:
            base=Path.home()/'Library/Application Support/ScopeDesk/SD200'
            collect_capture(base,path,token,(p,name,report),wave,step=step)
        require(path.is_file() and not path.is_symlink() and
                path.stat().st_size==HEADER+large.body_bytes(actual['fields']['InputPages']),'missing waveform')
        with path.open('rb') as f:
            capture=read_file(f,session=(p,name,report),step=step)
        require(identical(wave,capture['summary']) and
                bindings in (None,capture['bindings']),'recording drift')
        bindings=capture['bindings']
        require(capture.get('previousReference',0)==last.get(name,0),'incorrect previous reference')
        last[name]=capture['referenceTicks'][-1]
        result[section][name]=dict(sessionID=token,**raw)
        if rounds>1:
            result['localHistory'][phase]=dict(sessionID=token,lastReference=last[name],
                                                previousReference=capture['previousReference'],
                                                initialRecords=capture['initialRecords'],**raw)
        result['independentSnapshots']+=1
        seen[name]=report
        if through==phase:
            return result
    require(through=='live','invalid stop')
    before=p.read('desk-front').copy()
    before['manualChecks']=[seen[k] for k in 'AB']
    require(identical(before,p.read('desk-'+mode)),'ScopeDesk mismatch')
    result.update(analogTestBusMaster=True,analogWaveformDMA=True,analogTrigger=False)
    return final_checks(p,result)


if __name__=='__main__':
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('path',type=Path)
    ap.add_argument('--version',type=int)
    ap.add_argument('--through',choices=('manual-a','manual-b','live')+tuple(f'manual-{n}-{card}' for n in (2,3,4) for card in 'ab'),default='live')
    ap.add_argument('--collect',action='store_true',help='import one verified ScopeDesk recording')
    args=ap.parse_args()
    try:
        if args.version is not None:
            parsed=verify_binding(args.path,args.version,args.through,collect=args.collect)
        else:
            require(args.through=='live' and not args.collect,'a file does not have an intermediate phase')
            with args.path.open('rb') as file:
                parsed=read_file(file)
        print(json.dumps(parsed,indent=2,allow_nan=False))
    except (ValueError,TypeError,KeyError,IndexError,RuntimeError,OSError,OverflowError,struct.error) as exc:
        ap.error(str(exc))
