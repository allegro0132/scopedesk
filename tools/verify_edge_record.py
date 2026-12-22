"""Check a complete SD200E01 capture or a staged two-card session offline.

No driver or device access. Verify all numeric areas and both analog tests,
then independently check event order, TDC positions, DMA evidence and steps.
"""
import argparse
from base64 import b64decode
from hashlib import sha256
import json
from pathlib import Path
import struct
import sys

if __package__:
    from .collect_desk import evidence
    from .verify_trim import verify as verify_trim
    from .verify_analog import coefficients, validate_report, verify_binding as trials, verify_desk_front
    from .verify_calibration import NativePair, validate, require, check, final_checks
    from .verify_ring import link, wave_at, pairs
else:
    from collect_desk import evidence
    from verify_trim import verify as verify_trim
    from verify_analog import coefficients, validate_report, verify_binding as trials, verify_desk_front
    from verify_calibration import NativePair, validate, require, check, final_checks
    from verify_ring import link, wave_at, pairs

SPAN, SIZE = 1 << 28, 16640
FIELDS = dict(EdgeDMAReady=1, EdgeDMAFailure=0, EdgeDMARetained=0, EdgeEventBytes=80, EdgeEventTags=188,
              EdgeEventFailure=0, EdgeEventRestored=1, EdgeClosed=2, EdgeWaveAttempts=2, EdgeWaveFailure=0,
              EdgeSecondWaveFailure=0, EdgeWaveRestored=1, EdgeSecondWaveRestored=1)


def split(words):
    require(type(words) is list, 'word array')
    return tuple(x for pair in pairs(words) for x in pair)


def event_payload(words, *, load_mask=0, repeated_analog=False, routed=False, repeated_local=False, centered_us=None, centered_limit=40000, counter_us=None, return_us=None, shared_us=None, shared_limit=100000, records=2, ordered=False, series_previous=0, burst_us=None, shared_burst=False, local_steps=False, joint_previous=0):
    require(type(load_mask) is int and 0<=load_mask<=3 and
            (not load_mask or (routed and (counter_us is not None or (records in (2,4,8,16) and shared_us is not None))) or
             (not routed and centered_us is not None)),
            'termination on fixed inputs')
    require(type(series_previous) is int and (not series_previous or
            160000<series_previous<1<<61 and repeated_analog and records in (1,2,4,8,16) and ordered and
            centered_us is not None and not routed and not repeated_local), 'series timestamp baseline')
    require(not repeated_local or (records==2 and routed and not repeated_analog and counter_us is not None and
            return_us is None and centered_us is None),'local pair rearm context')
    minimum,maximum=124000,350000
    if shared_burst:
        require(routed and records in (4,8,16) and not any((repeated_local,repeated_analog,load_mask,series_previous,ordered))
                and all(x is None for x in (burst_us,counter_us,return_us,shared_us,centered_us)),
                'step listener context')
        minimum,maximum=1,850000+180000*(records-4)
    if burst_us is not None:
        require(not any((routed,repeated_local,repeated_analog,load_mask,series_previous,ordered)) and
                all(x is None for x in (counter_us,return_us,shared_us,centered_us)) and
                type(records) is int and records in (4,8,16) and type(burst_us) is int and
                518000+152000*(records-4)<=burst_us<645000+180000*(records-4),'comparator self-test deadline')
        minimum,maximum=burst_us,850000+180000*(records-4)
    require(type(shared_limit) is int and (shared_limit==100000 or
            (shared_limit in (160000,260000) and shared_us is not None and not shared_burst)),
            'shared observation limit')
    if shared_us is not None:
        require(routed and not repeated_local and not repeated_analog and counter_us is None and
                return_us is None and centered_us is None and type(shared_us) is int and
                0<shared_us<shared_limit,'shared listener deadline')
        minimum=shared_us
    if return_us is not None:
        require(routed and not repeated_analog and centered_us is None and counter_us is None and
                type(return_us) is int and 32000<=return_us<50000,'local return deadline')
        minimum=return_us+500
    if counter_us is not None:
        require(routed and not repeated_analog and centered_us is None and type(counter_us) is int and
                2250<=counter_us<(80500 if records==16 else 40500 if records in (4,8) else 22000),'internal counter capture deadline')
        minimum=counter_us
    require(type(centered_limit) is int and (centered_limit == 40000 or
            (centered_limit in (100000,200000) and centered_us is not None and not
             (routed or repeated_analog or shared_burst or local_steps or series_previous))), 'centered limit')
    if centered_us is not None:
        require(repeated_analog==bool(series_previous) and not routed and type(centered_us) is int and
                1<=centered_us<centered_limit,'centered readout deadline')
        minimum=centered_us+500
    require(type(records) is int and (records==2 or shared_burst or (records in (4,8,16) and shared_us is not None) or burst_us is not None or (records in (1,4,8,16) and centered_us is not None)
            or (records in (4,8,16) and counter_us is not None and shared_us is None and return_us is None)),
            'event count')
    require(type(local_steps) is bool and (not local_steps or
            (burst_us is not None and not routed and not shared_burst and records in (4, 8, 16))),
            'triplet on another acquisition')
    require(type(joint_previous) is int and (not joint_previous or
            0 < joint_previous < 1 << 61 and records == 4 and
            (shared_burst if routed else burst_us is not None and local_steps)), 'joint rearm context')
    grant=5*records+1
    require(type(words) is list and len(words)==32+grant+5, 'event length')
    bus, v = split(words[:16]), split(words[16:32])
    t = words[32:]
    require(all(type(x) is int and 0<=x<1<<64 for x in t),'event word')
    size = (32 if routed else 40)*records
    words_used, remaining = size//8, grant*8-size
    tags = 0x9c if routed else 0xbc
    master = link(bus,'events',size=size,engine=2,routed=routed,records=records,repeated_local=repeated_local,
                  repeated_analog=repeated_analog or bool(joint_previous and not routed),
                  repeated_listener=bool(joint_previous and routed))
    require(v[:2]==(13959,1) and v[2] in (0,4) and v[3] in (0,2) and
            v[4:6] in ((0,0),(0,16),(16,16)) and 1<=v[7]<=512 and 1<=v[11]<=512 and
            v[6]&~0x40000==0x401 and v[8]&0x470f==v[9]&0x470f==0x101 and
            v[10]&~0x40000==0x402 and v[10]==bus[25] and v[12:15]==(size,words_used,0) and
            grant*8>=v[15]>=v[16]>=v[17]==remaining and not any(x%8 for x in v[15:18]) and
            2<=v[18]<=1024 and v[19:24]==(2,0xd3,0xd3,0x9999c010,0x9999c010) and
            v[24] in (0,8192) and v[25:]==(8192,8192,v[24],tags,1,grant*8,128*records) and
            bus[9]==(73 if v[24] else 75),'timing readout or route')
    idle=t[-4]
    valid_idle = (idle in (0,size) if joint_previous else idle in (0,64) if repeated_local else
                  idle in (0,40*records) if repeated_analog else idle<=40 and not idle%8)
    require(not any(t[words_used:grant]) and t[grant]==0x90002 and valid_idle and t[-3]>0 and
            minimum<=t[-2]-t[-3]<maximum and t[-1]==(0x434f4d50<<32)|(0xc03^load_mask),
            'deferred acquisition and completion')
    if routed:
        require([n>>61 for n in t[:words_used]]==[2,3,7,4]*records,
                'routed tags, order or spare words')
    slots={k:[] for k in ((2,3,4,7) if routed else (2,3,4,5,7))}
    for i,word in enumerate(t[:words_used]):
        kind,value=divmod(word,1<<61)
        marker=bytes((0x79^j^(j>>8))&255 for j in range(i*8,i*8+8))
        require(kind in slots and value and word!=int.from_bytes(marker,'little'), 'invalid timing word')
        if ordered or records!=2 or centered_limit!=40000:
            j=len(slots[kind])
            require(j<records, 'excess tag')
            ok = (j<=len(slots[7]) if kind==2 else j<len(slots[2]) if kind==3 else j<len(slots[3]))
            if not ok and local_steps and kind in (5,7):
                group = [u >> 61 for u in t[5*j:5*j+5]]
                ok = (i-5*j in (1,2) and j==len(slots[3])==len(slots[4]) and
                      len(slots[2])==j+1 and
                      (group[0]==2 or (j>0 and group[0]==4 and t[5*j-1]>>61==2)) and
                      (group[4]==4 or (j+1<records and group[4]==2 and t[5*j+5]>>61==4)) and
                      sorted(group[1:-1])==[3,5,7])
            require(ok, 'invalid event order')
        slots[kind].append(value)
    require(all(len(x)==records for x in slots.values()),'tag count')
    require(not joint_previous or slots[2][0]-joint_previous >= 170001,'joint previous record still open')
    return master,slots


def timing(words, trace, data):
    upper,lower=struct.unpack_from('<II',data,8040)
    require(lower<upper<=255,'TDC calibration interval')
    master,slots=event_payload(words)
    result=[]
    prev=0
    for j in range(2):
        start,ref,stop,fine,sync=[slots[k][j] for k in (2,3,4,5,7)]
        dt=ref-start
        require(prev<start<ref==sync and 0<stop<=SPAN//64 and ((fine>>12)-ref == -19 or 0<=(fine>>12)-ref<160000) and
                160000<=dt<=SPAN//8*1250//8, 'trigger timeline')
        prev=ref
        code=fine&255
        clipped=min(max(lower,code),upper)
        # Integer phase ticks are sufficient after borrowing exactly one
        # phase tick for any nonzero fraction, before rounding down.
        phases=dt*16+((fine>>8)&15)-int(clipped>lower)
        first=phases//2500-1024
        seek=(first//16)*128
        cursor=trace[10 if j==0 else -11]
        require(first>=0 and seek+SIZE<=stop*64 and 64<=cursor<stop*64 and
                cursor%64==0 and cursor-64<=(first+1024)*8,'slot coverage')
        result.append(dict(slot=j+1,firstGroup=first,referenceIndex=1024,seekBytes=seek,
                           referenceTicks=str(ref),stopCount=stop,tdcCode=code,tdcClamped=clipped,
                           tdcBounds=[lower,upper],phase=(fine>>8)&15))
    return master,result


def waveform(packet,window,input_index,rising):
    idx = window['slot']-1
    bus,details=split(packet['link']),split(packet['details'])
    master=link(bus,'analog',size=SIZE)
    wave_at(bus,details,1|(idx<<8)|(window['seekBytes']//128<<9),'analog',size=SIZE)
    raw=b64decode(packet['payload'],validate=True)
    require(len(raw)==SIZE and sha256(raw).hexdigest()==packet['sha256'],'wave digest')
    samples=struct.unpack('<8320h',raw)
    require(not any(s&63 for s in samples),'unaligned ADC code')
    skip=window['firstGroup']%16
    delta=[]
    half=[]
    direction=1 if rising else -1
    for k in range(4):
        x=[s>>6 for s in samples[4*skip+k::4][:2048]]
        require(len(x)==2048 and min(x)>-512 and max(x)<511,'clipped waveform')
        d=(sum(x[1664:1920])-sum(x[128:384]))/256
        if k%2==input_index:
            center=(sum(x[128:384])+sum(x[1664:1920]))/512
            positive=[direction*(v-center)>=0 for v in x]
            edges=[j-1024 for j in range(704,1345)
                   if not any(positive[j-4:j]) and all(positive[j:j+4])]
            half.append(edges[0] if len(edges)==1 else None)
            middle=(sum(x[1280:1344])-sum(x[704:768]))/64
            require(64<=direction*d<=576 and direction*middle>=direction*d/2,'missing trigger step')
        else:
            require(abs(d)<=12,'step on unselected input')
        delta.append(d)
    require(abs(delta[input_index]-delta[input_index+2])<=32,'interleaved response')
    return dict(window,steps=delta,halfStepGroups=half,masterUS=master,sha256=packet['sha256'],groups=2048)


def verify_capture(report, name, rid, version, source='driverCache'):
    require(name in ('A','B') and rid.startswith('0x') and hex(int(rid,16))==rid and int(rid,16)>0,'identity')
    check(report,name,format='SD200E01',source=source)
    data=validate(report['table'],name,rid,version)
    if 'trim' in report:
        verify_trim(report['trim'],data,name,rid,version)
    front,_=validate_report(report['front'],'front-'+name.lower(),data,rid,version)
    summary,props=validate_report(report['edge'],'edge-'+name.lower(),data,rid,version,short_capture=True)
    require(summary.get('rangeMV')==front.get('rangeMV') and summary.get('filterMHz')==front.get('filterMHz'),
            'changed preset during short capture')
    trace=struct.unpack('<45Q' if version>=97 else '<33Q',b64decode(report['edge']['payload'],validate=True))
    master,windows=timing(report['events'],trace,data)
    require(type(report['waves']) is list and len(report['waves'])==2,'wave count')
    index,rising=summary['channel'],summary['rising']
    waves=[waveform(p,w,index,rising) for p,w in zip(report['waves'],windows)]
    predicted=coefficients(data,index,rising,prediction=True,version=version,range_mv=front.get("rangeMV",1000),band=front.get("filterMHz"))
    summary.update(source=source,predictedStep=predicted,eventBytes=80,eventMasterUS=master,windows=waves,received=2*SIZE,
                   retained=32768,timebaseVerified=False,calibrated=False,sharedTrigger=False)
    return summary,dict(props,**FIELDS)


def verify_time_stop(root):
    """First A0 hardware edges passed. v90 rejected both TDC words before readout."""
    p=NativePair(90,Path(root))
    result=trials(root,90,'front-b',pair=p)
    name='A'
    report=p.read('A-capture')
    require(report==p.read('A-capture-cache') and set(report)=={'format','source','table','front','edge','events','waves'}
            and report['table']==p.read('A-calibration') and report['front']==p.read('A-front'),
            'cache mismatch or unexpected evidence')
    check(report,'capture-a',source='driverCache',format='SD200E01',waves=[])
    data=validate(report['table'],name,p.ids[0],90)
    edge,props=validate_report(report['edge'],'edge-a',data,p.ids[0],90)
    trace=struct.unpack('<33Q',b64decode(report['edge']['payload'],validate=True))
    master,windows=timing(report['events'],trace,data)
    _,slots=event_payload(report['events'])
    differences=[(value>>12)-ref for value,ref in zip(slots[5],slots[3])]
    require(differences==[-19,-19] and
            [(w['firstGroup'],w['seekBytes']) for w in windows]==[(34827,278528),(64328,514560)],
            'unrecognized v90 timeline')
    props.update(dict(FIELDS,EdgeDMAReady=0,EdgeDMAFailure=1,EdgeClosed=0,
                      EdgeWaveAttempts=0,EdgeWaveRestored=0,EdgeSecondWaveRestored=0))
    require(not p.last['A'].keys() & props.keys(),'duplicate capture')
    p.last['A']=dict(p.last['A'],**props)
    p.snapshot('capture-a',aligned=True)
    for key in ('B-capture','B-capture-cache','A-full','B-full'):
        require(not p.path(key).exists(),key+' after stop')
    result['independentSnapshots']+=1
    edge.update(eventBytes=80,eventMasterUS=master,coarseMinusReference=differences,
                events=[hex(w) for w in report['events'][32:42]],offlineWindows=windows,
                eventRestored=True,hardwareEdges=2,waveAttempts=0)
    result['analog']['capture-a']=edge
    result.update(stoppedAt='capture-a',failure='tdcBeforeReference',analogTestBusMaster=True,
                  analogWaveformDMA=False,pciCommands=[p.last[n]['PCICommand'] for n in 'AB'])
    return result


def capture_step(p,result,name,rid):
    version=p.version
    key='capture-'+name.lower()
    report=p.read(name+'-capture')
    require(report==p.read(name+'-capture-cache') and report['table']==p.read(name+'-calibration')
            and report['front']==p.read(name+'-front'),'cached data or identity changed')
    summary,props=verify_capture(report,name,rid,version)
    require(('trim' in report)==(p.last[name].get('TrimReady')==1),
            'ADC adjustment missing or unexpected')
    if 'trim' in report:
        require(report['trim']==p.read(name+'-adc-trim'),'ADC adjustment changed')
    if version>=95:
        summary['scopeDesk']=evidence(p,name,False)
    require(not props.keys() & p.last[name].keys(),'duplicate acquisition')
    p.last[name]=dict(p.last[name],**props)
    p.snapshot(key,aligned=True)
    result['analog'][key]=summary
    result['independentSnapshots']+=1
    return key


def verify_short_reverse_stop(root,version=95):
    """The controller reached the second completion while returning towards the starting plateau."""
    p=NativePair(version,Path(root))
    result=trials(root,version,'front-b',pair=p)
    if version>=97:
        result['frontResponses']=verify_desk_front(p,result)
    require(version in (95,96,97),'unknown reverse stop')
    second=version==97
    if second:
        capture_step(p,result,'A',p.ids[0])
    card='B' if second else 'A'
    rid=p.ids[int(second)]
    key='capture-'+card.lower()
    report=p.read(card+'-capture')
    require(report==p.read(card+'-capture-cache') and set(report)=={
        'format','source','table','front','edge','events','waves','trim'}
        and all(report[k]==p.read(card+'-'+label) for k,label in (
            ('table','calibration'),('front','front'),('trim','adc-trim'))),
        'saved diagnostic, trim or cache changed')
    check(report,key,format='SD200E01',source='driverCache',waves=[])
    d=validate(report['table'],card,rid,version)
    e=report['edge']
    check(e,card+' edge',test='edge',card=card,registryID=rid,passed=False,tableSHA256=sha256(d).hexdigest())
    raw=b64decode(e['payload'],validate=True)
    observed={
        95: ('4865bcee2954ba83f79f7bdcd2ef6c3d538780d270f76a2afd63d582f15854c5',
             '718c57ec6bb719abe861201e816c4cb50718a54f06f19f2fc7a4ddac24ca9147',
             (95,41,314600,353507,936,201),(671,20)),
        96: ('f5c0b5411298ddd4188ab8d7fe483f10bdde388f23c2e3419aa1e38690c5d218',
             'fa007563134f0e649a7f85a735d2e8e6246fced556992cba595d7e2eb81feab9',
             (101,44,345100,379354,1020,209),(744,21)),
        97: ('450f12b3de59f5e13daa08cd675d83d895e71177533a620505937b060aa8780d',
             '14e71358ac5c4aa0c06a70751f5cba9c7694f75c5ae8867d75d310c4ddea71e3',
             (108,47,375100,430264,984,209),(708,17)),
    }
    slots=10 if second else 7
    expected=(0,0,0,1,1,1,2) if second else (0,0,0,1,1,2)
    count=len(expected)
    payload_digest,event_digest,budgets,polls=observed[version]
    require(e['passed'] is False and len(raw)==8*(slots*4+5) and
            sha256(raw).hexdigest()==e['sha256']==payload_digest,'wrong first trace')
    m=split(e['meta'])
    levels=coefficients(d,int(second),not second,version=version)[1]
    caps=[struct.unpack_from('<I',d,692+i*12)[0] for i in (0,1)]
    require(m[:16]==(0x51600000+version-5,0,int(rid,16)&0xffffffff,int(rid,16)>>32,
                     16,7,0x201f8,0xc03,int(second),int(not second),levels[0]|caps[0]<<16,levels[1]|caps[1]<<16,
                     *budgets[:4]) and
            m[16:]==(*budgets[4:],0x7c7f,count,1,0xffffffff,65535,65535,0x10df,0x11df,0x10df,15,*polls,0,1250),
            'control error, level, route, restoration or budget')
    trace=struct.unpack(f'<{4*slots+5}Q',raw)
    points=[]
    for i,n in enumerate(expected):
        info,us,pos,done=trace[4*i:4*i+4]
        state,status=info&0xffffffff,info>>32
        require((state,status,done)==(10 if n==2 else 5,0xc03,n) and
                (pos==0 if n==2 else 64<=pos<(1<<24)-4096 and pos%64==0) and
                (not i or (us-points[-1]['us'] >= (2000 if i in (1,4) else 30000)
                            and (done!=points[-1]['done'] or pos>points[-1]['position']))),
                'unexpected point')
        points.append(dict(state=state,done=done,status=status,us=us,position=pos))
    unset=(1<<64)-1
    require(trace[4*count:]==(0,0,unset,unset)*(slots-count)+(2,0x46,0x3c076,unset,unset), 'extra point or route')
    ev=report['events']
    require(sha256(struct.pack('<48Q',*ev)).hexdigest()==event_digest and
            ev[:3]==[0xd0000001c,0xc0,0x300000003] and abs(ev[3]-m[15])<=1 and
            ev[5:8]==[0x22a4,0xffff,2] and ev[9:12]==[0,0,unset] and
            ev[32:45]==[0]*11+[0x70002,16] and ev[46:]==[0,0],
            'unexpected event transfer or flags')
    props=dict(FIELDS,EdgeDMAReady=0,EdgeDMAFailure=1,EdgeEventFailure=28,EdgeEventBytes=0,
               EdgeEventTags=0,EdgeClosed=0,EdgeWaveAttempts=0,EdgeWaveRestored=0,EdgeSecondWaveRestored=0,
               EdgeFailure=16,EdgeStage=7,EdgeReady=0,EdgeFlags=0x7c7f,EdgeInput=int(second),EdgeRising=int(not second),
               EdgePoints=count,EdgeReturned=1)
    require(not p.last[card].keys() & props.keys(),'duplicate capture')
    p.last[card]=dict(p.last[card],**props)
    p.snapshot(key,aligned=True)
    absent=['A-full','B-full','live']
    if not second:
        absent.extend(['B-capture','B-capture-cache','B-desk'])
    require(not p.path(card+'-desk').read_bytes() and not any(p.path(k).exists() for k in absent)
            and not (p.root/f'v{version}-{card}.pxedge').exists(),'actions after stop')
    result['independentSnapshots']+=1
    result['analog'][key]=dict(points=points,decimation=1250,channel=int(second),rising=not second,
        eventBytes=0,eventRestored=True,waveAttempts=0,controllerRestored=True,
        scopeDesk=dict(transport='inProcess',savedDiagnostic=True,recording=False))
    result.update(stoppedAt=key,failure='unexpectedSecondCompletionDuringReverse',
                  analogTestBusMaster=second,analogWaveformDMA=second,
                  pciCommands=[p.last[n]['PCICommand'] for n in 'AB'])
    return result


def verify_binding(root,version,through='live'):
    p=NativePair(version,Path(root))
    result=trials(root,version,'front-b',pair=p)
    if version>=97:
        result['frontResponses']=verify_desk_front(p,result)
    result.update(analogTestBusMaster=True,analogWaveformDMA=True)
    for name,rid in zip('AB',p.ids):
        key=capture_step(p,result,name,rid)
        if through==key:
            return result
    require(through=='live','unknown validation stage')
    return final_checks(p,result)


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('path',type=Path)
    parser.add_argument('--version',type=int,help='session number for a directory')
    parser.add_argument('--through',choices=('capture-a','capture-b','live'),default='live')
    args=parser.parse_args()
    try:
        if args.path.is_dir() and args.version:
            out=verify_binding(args.path,args.version,args.through)
        else:
            require(args.path.stat().st_size<=1048576,'file too large')
            obj=json.loads(args.path.read_bytes())
            a=obj['table']
            require(obj['source'] in ('fixture','driverCache'),'source')
            out=verify_capture(obj,a['card'],a['registryID'],a['version'],obj['source'])[0]
        print(json.dumps(out,indent=2))
    except (OSError,KeyError,ValueError,IndexError,TypeError,OverflowError,struct.error) as exc:
        sys.exit(f'Invalid SD200 edge capture: {exc}')
