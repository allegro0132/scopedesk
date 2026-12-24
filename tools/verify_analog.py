"""Offline independent check of SD200 mode-4 front-end and analog edge tests."""
from base64 import b64decode
from hashlib import sha256
from pathlib import Path
import argparse
from functools import lru_cache
from types import MappingProxyType
import math
import json
import struct

if __package__:
    from .verify_calibration import NativePair, validate, inspect_pair, final_checks, require, check
    from .calibration_map import layout, control_keys, Key, HIGH_Z, DC
else:
    from verify_calibration import NativePair, validate, inspect_pair, final_checks, require, check
    from calibration_map import layout, control_keys, Key, HIGH_Z, DC

STEPS = ('front-a', 'front-b', 'edge-a', 'edge-b')
POINTS = (0, 0, 0, 1, 1, 1, 2)
UINT32 = (1 << 32) - 1


SUPPORTED_PRESET_VERSION = 308
WIDE_CODES = {0x3001:20000, 0x3002:50000}


def pack_preset(mv,band,version):
    require(type(mv) is int and type(band) is int and band in (20,175,300),'invalid analog settings')
    key={span:code for code,span in WIDE_CODES.items()}.get(mv,mv)+16384*(20,175,300).index(band)
    require(unpack_preset(key,version)==(mv,band),'noncanonical range')
    return key


def cap_offset(mv,i):
    return 692+12*i+4*((mv>=2000)+(mv>=20000))


def transition_us(mv,dac_us):
    if mv>=20000:
        return (600 if mv==50000 else 650)+dac_us
    return 650+(dac_us or 6000)


def unpack_preset(field, version):
    require(type(field) is int and 0<=field<65536 and type(version) is int and
            100<=version<=SUPPORTED_PRESET_VERSION,'invalid analog selector')
    slot,code=divmod(field,16384)
    mv=WIDE_CODES.get(code,code)
    require(slot<3 and (slot==0 or version>=114) and
            (mv in (1000,10000) or (version>=103 and mv in (2000,5000)) or
             (version>=126 and mv in (100,200,500)) or (version>=130 and mv==50) or
             (version>=135 and mv in (20000,50000))),'unknown range or filter')
    return mv,(20,175,300)[slot]


SWEEP_ITEMS=[(mv,band) for band in (20,175,300)
             for mv in (50,100,200,500,1000,2000,5000,10000,20000,50000)]


def unpack_sweep(field,version):
    if type(field) is int and 0xd000<=field<0xd000+900:
        require(type(version) is int and 149<=version<=SUPPORTED_PRESET_VERSION,'unsupported mixed sweep')
        x,y=divmod(field-0xd000,30)
        require(x!=y,'same setting must use a single preset')
        return SWEEP_ITEMS[x],SWEEP_ITEMS[y]
    item=unpack_preset(field,version)
    return item,item


def trial_band(version):
    """Disconnected profile only. DC calibration is bandwidth-specific."""
    return 20 if version >= 98 else 300


def full_width_mv(version, range_mv):
    return 90 if version>=107 and range_mv==2000 else 0


@lru_cache(maxsize=1)
def _cell_positions():
    # Only the layout is common. Values always come from the current
    # board and are unpacked for each input and selector independently.
    positions={k.key:k.offset for k in layout()}
    points={(f,tuple(sorted(d.items()))):pos for f,pos,_,d in control_keys()}
    return MappingProxyType(positions),MappingProxyType(points)


def coefficients(data, i, rising, *, prediction=False, level_mv=0, version=97, range_mv=1000, step_scale=False, width_mv=0, band=None):
    if band is None:
        band=trial_band(version)
    require(type(band) is int and (band==trial_band(version) or
            114<=version<=SUPPORTED_PRESET_VERSION and band in (175,300)), 'invalid front-end bandwidth')
    require(range_mv==1000 or (version>=100 and range_mv==10000) or (version>=103 and range_mv in (2000,5000))
            or (version>=126 and range_mv in (100,200,500)) or (version>=130 and range_mv==50)
            or (version>=135 and range_mv in (20000,50000)),'range outside test presets')
    require(abs(level_mv)<=min(40,range_mv//125*5),'trigger outside internal excursion')
    require(type(width_mv) is int and (width_mv==0 or
            (range_mv==2000 and width_mv in (70,80,90)) or
            (version>=303 and width_mv==60 and range_mv==1000 and band==300 and
             i==1 and rising and level_mv==0)), 'unsupported trigger hysteresis')
    factor=range_mv/1000.
    positions,points=_cell_positions()
    def get(key, kind='f'):
        return struct.unpack_from('<' + kind, data, key)[0]
    def adc(f, kind='f'):
        return get(positions[Key(f,i,4,HIGH_Z,DC,band,range_mv)],kind)
    def lookup(f, desc, kind='f'):
        return get(points[f,tuple(sorted(desc.items()))],kind)
    slope = lookup(114,{0xb0:i*2,0x40:1e6,0x58:factor})
    mid, span, zero = adc(11,'I'), adc(12), adc(13)
    require(32 <= slope <= 2e6 and 0.75*factor <= span <= 1.25*factor and
            8192 <= mid <= 57344 and abs(zero) <= factor, 'invalid front-end values')
    bias = [int((zero-x)*slope+mid+0.5) for x in [0.,-.125*factor,.125*factor]]
    base,up,down = bias
    minimum,maximum=(250,375) if range_mv==50 else (500,12000)
    require(24576 <= base <= 40960 and 8192 <= down < base < up <= 57344 and
            minimum <= up-base <= maximum and minimum <= base-down <= maximum and abs(up+down-2*base)<=1,
            'offset step outside trial limits')
    center = (mid-base)/slope + zero
    require(abs(center)<=.001*factor, 'unusable initial center')
    level=level_mv/1000.
    thresholds,actual = [],[]
    for high in (False,True):
        def control(dac):
            return lookup(10,{0x38:i,0x68:dac,0x70:10280 if rising else 10171,
                              0x78:10470 if high else 10469},'f' if dac else 'I')
        middle, scale = control(0),control(1)
        require(512 <= middle <= 3584 and 1000 <= scale <= 5000, 'invalid threshold data')
        v=level
        if rising != high:
            sign=1 if high else -1
            v+=sign*(width_mv/1000. if width_mv else .025*factor)
            v+=sign*(span/scale)*scale*.0275
        target = int(middle-(center-v)*(scale/span)+.5)
        require(1024 <= target <= 3072, 'edge outside trial limits')
        thresholds.append(target)
        actual.append(center-(span/scale)*(middle-target))
    shift=width_mv/1000.-.025*factor if width_mv else 0.
    require(-.101*factor<=actual[0]<actual[1]<=.101*factor and
            .044*factor+shift<=actual[1]-actual[0]<=.061*factor+shift and
            level-.0007*factor<=actual[int(rising)]<=level+.0007*factor,'unusable comparator margin')
    if width_mv==60:
        require(-.096<=actual[0]<=-.081, 'clock pilot rearm margin')
    if step_scale:
        mv=span*1000/1024
        return dict(tableSHA256=sha256(data).hexdigest(),mvPerCode=mv,
                    predictedMV=(1 if rising else -1)*(up-down)*1000/slope,
                    lowMV=actual[0]*1000,highMV=actual[1]*1000,
                    lowDAC=thresholds[0],highDAC=thresholds[1],
                    activeCode=(actual[int(rising)]-center)*1024/span)
    if prediction:
        return (1 if rising else -1)*(up-down)*1024/(span*slope)
    return bias,thresholds


def frames(payload):
    raw = [((x & 1023)^512)-512 for x in struct.unpack('<672I',payload)]
    require(min(raw)>-512 and max(raw)<511, 'clipped FIFO')
    sums = [[sum(raw[j+96*i:96*(i+1):4]) for j in range(4)] for i in range(7)]
    masks = []
    for index in (0,3):
        mask = 0
        for lane in range(4):
            start,up,down,finish = (sums[k][lane] for k in range(index,index+4))
            require(abs(start)<=120*24 and abs(finish-start)<=12*24, 'baseline or drift')
            up -= start
            down = start-down
            if 32*24 <= up <= 288*24 and 32*24 <= down <= 288*24 and abs(up-down)<=32*24:
                mask |= 1<<lane
            else:
                require(max(abs(up),abs(down))<=12*24,'unbalanced response or crosstalk')
        masks.append(mask)
    pop = [bin(m).count('1') for m in masks]
    require(pop[0]==pop[1] and pop[0] in (1,2) and not masks[0]&masks[1], 'dependent input paths')
    return dict(frames=7, fifoMasks=masks, samplesPerMean=24, signedCodeSums=sums)


def edge(payload, *, full_rate=False, version=90, previous_receiver=None):
    ceiling=16*(1<<28) if full_rate else 16777216-4096
    order = (0,0,0,1,1,1,1,1,1,2) if version>=97 else POINTS
    trace = struct.unpack(f'<{4*len(order)+5}Q',payload)
    before,active,after,cursor,total=trace[-5:]
    require(previous_receiver is None or (version>=102 and full_rate and
            type(previous_receiver) is int and previous_receiver==0x3c076), 'stale receiver')
    match=before==previous_receiver==0x3c076
    require((cursor,total)==(0,2) and (before&UINT32 in (0,2,0x4000) or match) and
            before>>32 in (0,15) and active>>32 in (before>>32,0x6000f) and
            after>>32==before>>32, 'reference route not restored')
    points = []
    for i,n in enumerate(order):
        info,t,pos,done = trace[4*i:4*i+4]
        state,status = info&UINT32,info>>32
        require(done==n and state==(10 if n==2 else 5) and status&256==0 and t<300000,
                'edge order changed')
        require((pos==0 and status==0xc03) if n==2 else 64<=pos<ceiling, 'position')
        if i:
            last=points[-1]
            require(t-last['us'] >= (2000 if i in (1,4) else 30000), 'missing settling time')
            if done==last['done']:
                require(pos>last['position'], 'stalled waiting for reference')
        points.append(dict(us=t,position=pos,done=done,state=state,status=status))
    return dict(points=points,receiver=[v&UINT32 for v in trace[-5:-2]],
                hardwareRecords=2,softwareReferencePulses=0,decimation=1 if full_rate else 1250)


def serial_budget(data,version,test,index,range_mv=1000,band=None,*,sweep=None):
    edge_mode=test=='edge'
    if version<93:
        return (94,40,304600,[0,0]) if edge_mode else (70,30,302600,[0,0])
    paths=((range_mv,band),)*2 if sweep is None else sweep
    require(not edge_mode or paths[0]==paths[1],'mixed preset on scalar edge')
    caps=[struct.unpack_from('<I',data,cap_offset(paths[i][0],i))[0] for i in range(2)]
    require(max(caps)<=65535,'invalid compensation code')
    # Reconstruct two independent enter/leave transactions per channel.
    writes,commands,delay=(66,28,182000) if edge_mode else (42,18,180000)
    if version>=96:
        added=3 if edge_mode else 4
        commands+=added
        writes+=2*added
        delay+=30500
    if edge_mode and version>=97:
        commands+=9
        writes+=21
        delay+=90000
    for i,cap in enumerate(caps):
        range_mv,band=paths[i]
        offsets,_=coefficients(data,i,not edge_mode or not index,version=version,range_mv=range_mv,band=band)
        for dac in [offsets[0],offsets[index+1 if edge_mode else 0]]:
            bias=int(dac!=32768)
            changed=bias+int(bool(cap))
            writes+=5+2*changed
            commands+=2+changed
            delay+=transition_us(range_mv,30000*bias+10000*bool(cap))
    return writes,commands,delay,caps


def validate_report(report, key, data, rid, version, *, full_rate=False, previous_receiver=None, short_capture=False):
    test, slug = key.split('-')
    role, index = slug.upper(), 'ab'.index(slug)
    require(key in STEPS and len(data)==28672, 'unknown trial')
    check(report,key,card=role,registryID=rid,test=test,passed=True,tableSHA256=sha256(data).hexdigest())
    require(report['passed'] is True, 'failure flag')
    payload = b64decode(report['payload'],validate=True)
    require(len(payload)==(2688 if test=='front' else 360 if version>=97 else 264) and sha256(payload).hexdigest()==report['sha256'],
            'wrong report payload')
    m = report['meta']
    require(type(m) is list and len(m)==16 and all(type(x) is int and 0<=x<1<<64 for x in m), 'header')
    low, high = [v&UINT32 for v in m], [v>>32 for v in m]
    require(m[:2]==[0x51600000+version-5,int(rid,16)] and low[2]==0 and m[3]==0 and
            low[7]<=high[7]<1450000 and low[11]==high[11]==0xffff, 'metadata')
    rising=not index
    level_mv=choice=0
    require(not short_capture or (test=='edge' and not full_rate), 'conflicting edge modes')
    selected_short=short_capture and version>=249
    if (version>=94 and full_rate and test=='edge') or selected_short:
        choice=low[4]>>16
        require(1<=choice<=68,'invalid trigger selection')
        step,pair=divmod(choice-1,4)
        index=pair%2
        rising=pair<2
        level_mv=(step-8)*5
    slot=5 if test=='front' else 6
    range_mv,band=1000,trial_band(version)
    paths=((range_mv,band),)*2
    if version>=100:
        field,high[slot]=divmod(high[slot],1<<16)
        paths=unpack_sweep(field,version)
        range_mv,band=paths[0]
    mixed=paths[0]!=paths[1]
    require(not mixed or (test=='front' and not full_rate),'unsupported mixed capture')
    writes,commands,delay,caps=serial_budget(data,version,test,int(not rising),range_mv,band,sweep=paths)
    if test=='front':
        result = frames(payload)
        require(high[2]==6 and m[4]==7 and low[5]==writes and high[5]==commands and
                28<=low[6]<=35 and high[6]==672 and low[7]==delay and
                2*commands<=low[8]<=high[8]<=3082 and result['fifoMasks']==[low[9],high[9]] and
                low[10]==0x4003 and high[10] in ((0x00100007,0x02100207) if version>=96 else (7,)),
                'front budgets or event restoration')
        if version>=96:
            result.update(eventModes=[(high[10]>>n)&255 for n in (8,16,24)],
                          defaultSourceRequested=True)
        for i in range(2):
            b,levels = coefficients(data,i,True,version=version,range_mv=paths[i][0],band=paths[i][1])
            require(m[12+i]==sum(x<<(16*j) for j,x in enumerate([*b,caps[i]])) and
                    levels==[low[14+i],high[14+i]], 'front calibration mismatch')
        props=dict(AnalogFailure=0,AnalogStage=6,AnalogReady=1,AnalogFlags=0x4003,AnalogFrames=7,
                   AnalogMask0=low[9],AnalogMask1=high[9],AnalogReturned=1)
    else:
        result = edge(payload,full_rate=full_rate,version=version,previous_receiver=previous_receiver)
        if full_rate and version>=102:
            result['mux']=[v>>32 for v in struct.unpack_from('<3Q',payload,len(payload)-40)]
        count=len(result['points'])
        _,levels = coefficients(data,index,rising,level_mv=level_mv,version=version,range_mv=range_mv,
                                width_mv=full_width_mv(version,range_mv) if full_rate or selected_short else 0,band=band)
        require(high[2]==10 and low[4]==(index|choice<<16) and high[4]==int(rising) and [levels[0],caps[0],levels[1],caps[1]]==[(m[5]>>(16*j))&65535 for j in range(4)] and
                low[6]==writes and high[6]==commands and low[7]==delay and 4+2*commands<=low[14]<=low[8]<=3082 and
                writes<=high[8]<=1872 and low[9]==0x7fff and high[9]==count and low[10]==1 and high[10]==0xc03 and
                low[12]==0x10df and high[12]==0x11df and low[13]==0x10df and high[13]==31 and
                count<=high[14]<=127+count and not low[15] and high[15]==result['decimation'],'edge budgets or calibration')
        props=dict(EdgeFailure=0,EdgeStage=10,EdgeReady=1,EdgeFlags=0x7fff,EdgeInput=index,
                   EdgeRising=int(rising),EdgePoints=count,EdgeReturned=1)
        if selected_short:
            props['EdgeChoice']=choice
        result.update(channel=index,rising=rising)
        if choice:
            result.update(triggerChoice=choice,levelMV=level_mv)
    if version>=93:
        result.update(compensationCodes=caps,settleUS=delay)
    if mixed:
        result.update(sweepKey=field,rangesMV=[x[0] for x in paths],filtersMHz=[x[1] for x in paths])
        props.update(AnalogSweep=field,AnalogRange0MV=paths[0][0],AnalogBandwidth0MHz=paths[0][1],
                     AnalogRange1MV=paths[1][0],AnalogBandwidth1MHz=paths[1][1])
    elif version>=98:
        result.update(filterMHz=band)
    if version>=100 and not mixed:
        result.update(rangeMV=range_mv)
        if test=='front':
            props.update(AnalogRangeMV=range_mv)
            if version>=114:
                props.update(AnalogBandwidthMHz=band)
    result.update(sha256=report['sha256'],elapsedUS=high[7],serialWrites=low[5 if test=='front' else 6],
                  controllerRestored=True, pciRestored=True)
    return result,props


def verify_desk_front(pair,result):
    """Recompute the four display rows independently from each raw FIFO packet."""
    state=pair.read('desk-front')
    check(state,'ScopeDesk front-end',applicationVersion=pair.version,installedHost=True,ready=True,
          transport='inProcess',tables=2,reports=2,edgeWindows=0,
          adjusted=sum(pair.last[n].get('TrimReady',0) for n in 'AB'))
    require(state['endpoints']==[dict(port=i+2,registryID=rid,version=pair.version)
                                 for i,rid in enumerate(pair.ids)],'ScopeDesk targets')
    readings=state['frontResponses']
    require(type(readings) is list and len(readings)==4,'number of front-end channels')
    for name,rid in zip('AB',pair.ids):
        table=validate(pair.read(name+'-calibration'),name,rid,pair.version)
        front=result['analog']['front-'+name.lower()]
        rows=front['signedCodeSums']
        for i,mask in enumerate(front['fifoMasks']):
            columns=[j for j in range(4) if mask&(1<<j)]
            def mean(index):
                return sum(rows[index][j] for j in columns)/(24*len(columns))
            up,down=mean(3*i+1),mean(3*i+2)
            selected=[r for r in readings if r['card']==name and r['input']==i]
            require(len(selected)==1 and selected[0]['columns']==columns,'front-end identity or FIFO columns')
            expected=dict(initial=mean(0),returned=mean(6),positive=up,negative=down,
                          measuredStep=up-down,predictedStep=coefficients(table,i,True,prediction=True,version=pair.version,
                          range_mv=front.get('rangesMV',[front.get('rangeMV',1000)]*2)[i],
                          band=front.get('filtersMHz',[front.get('filterMHz')]*2)[i]))
            for k,v in expected.items():
                got=selected[0][k]
                require(type(got) in (float,int) and math.isclose(got,v,rel_tol=0,abs_tol=1e-8),
                        'ScopeDesk front-end '+name+str(i)+' '+k)
    return readings


def verify_binding(root,version=89,through='live',*,pair=None):
    p=NativePair(version,Path(root)) if pair is None else pair
    require(p.version==version,'binding version')
    result=p.run()
    inspect_pair(p,result)
    if version>=92:
        if __package__:
            from .verify_trim import inspect_trims
        else:
            from verify_trim import inspect_trims
        inspect_trims(p,result)
    result.update(analog={},externalConnection=False,analogWaveformDMA=False,
                  externalChannelMappingVerified=False,analogTestBusMaster=False)
    for key in STEPS:
        test,slug=key.split('-')
        name=slug.upper()
        rid=p.ids['ab'.index(slug)]
        r=p.read(name+'-'+test)
        require(p.read(name+'-'+test+'-cache')==r,'report changed')
        table=validate(p.read(name+'-calibration'),name,rid,version)
        summary,extra=validate_report(r,key,table,rid,version)
        if version>=100 and test=='edge':
            require(summary['rangeMV']==p.last[name]['AnalogRangeMV'] and
                    summary['filterMHz']==p.last[name].get('AnalogBandwidthMHz',20),'unqualified edge preset')
        require(not p.last[name].keys() & extra.keys(),key+' already present')
        p.last[name]=dict(p.last[name],**extra)
        p.snapshot(key,aligned=True)
        result['analog'][key]=summary
        result['independentSnapshots']+=1
        if through==key:
            return result
    require(through=='live','unexpected stop')
    return final_checks(p,result)


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root',type=Path,nargs='?',default=Path('build'))
    parser.add_argument('--version',type=int,default=89)
    parser.add_argument('--through',choices=(*STEPS,'live'),default='live')
    args=parser.parse_args()
    try:
        print(json.dumps(verify_binding(args.root,args.version,args.through),indent=2))
    except (OSError,ValueError,KeyError,TypeError,IndexError,RuntimeError) as exc:
        raise SystemExit(f'Invalid analog session: {exc}')
