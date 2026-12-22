"""Recalculate quiet hardware comparator checks from local numeric tables.

No device access. A control setting, wait and changing byte counter are
verified separately. These reports contain no waveform or absolute time.
"""
from functools import lru_cache
from hashlib import sha256
import argparse
import json
from pathlib import Path
import struct

if __package__:
    from .calibration_map import layout, control_keys, Key, HIGH_Z, DC, AC
    from .verify_analog import verify_binding as trials, verify_desk_front, unpack_preset, cap_offset, transition_us
    from .verify_calibration import NativePair, final_checks, require, validate
else:
    from calibration_map import layout, control_keys, Key, HIGH_Z, DC, AC
    from verify_analog import verify_binding as trials, verify_desk_front, unpack_preset, cap_offset, transition_us
    from verify_calibration import NativePair, final_checks, require, validate


def identical(x,y):
    return json.dumps(x,sort_keys=True,allow_nan=False)==json.dumps(y,sort_keys=True,allow_nan=False)


@lru_cache(maxsize=1)
def positions():
    return ({k.key:k.offset for k in layout()},
            {(f,tuple(sorted(d.items()))):pos for f,pos,_,d in control_keys()})


def relative_selector(tag, inputs, *, single, held=0):
    """Decode the shared 12-bit fraction, slope, input and width payload."""
    step=((tag>>2)&255)-100
    side=tag&3
    channel,rising=side&1,side<2
    span=inputs[channel][0]
    width=(tag>>10)&3
    percent=(0,1,5,10)[width]
    require(-100<=step<=100 and abs(step+(-4 if rising else 4)*percent)<=110,
            'invalid signed level or rearm')
    n=abs(step)
    side|=4*(step<0)
    if n%2 or (n*span)%400:
        code=0xe000|(n<<3)|side
    elif n<40:
        code=512+4*n+side
    else:
        require(width or not single,'duplicate v207 or v208 input tag')
        code=(1+8*(n//20-2) if n%20==0 else 256+4*(n-40))+side
    if held:
        index=held&255
        require(not single and 0<held<4096 and (not index or 128<=index<=208 and index!=168),
                'invalid independent vertical center')
        position=divmod(index-128,9)[channel]-4 if index else 0
        shifted=2*step-25*position
        require(abs(shifted)<=200 and abs(shifted+(-8 if rising else 8)*percent)<=220,
                'trigger outside shifted window')
    key=code|(width<<10)|(held<<16)
    return key, channel, rising, span*step*5//2, percent


def record_selector(step, inputs, side, width, held=0):
    """Encode 1/2000-span levels while retaining each older canonical code."""
    require(type(step) is int and -500<=step<=500 and type(side) is int and 0<=side<=3 and
            type(width) is int and 0<=width<=3 and type(held) is int and 0<=held<4096,
            'record threshold arguments')
    if step%5==0:
        return relative_selector(width<<10 | (step//5+100)<<2 | side,inputs,single=False,held=held)
    n=abs(step)
    family=8+n//128
    code=family*4096+width*1024+(n%128)*8+(4 if step<0 else 0)+side
    ch=side&1
    return code | held<<16, ch, side<2, step*inputs[ch][0]//2, (0,1,5,10)[width]


def settings(data,mv,key,band=20,*,version=111,receive=False,other=None):
    require(type(band) is int and band in (20,175,300),'receiver bandwidth')
    require(type(key) is int and type(mv) is int and type(version) is int and
            (mv in (1000,2000,5000,10000) or version>=126 and mv in (100,200,500) or version>=130 and mv==50
             or version>=135 and mv in (20000,50000)),
            'invalid centered selection')
    if other is not None:
        require(type(other) is tuple and len(other)==2 and all(type(x) is int for x in other) and
                other[0] in (50,100,200,500,1000,2000,5000,10000,20000,50000) and
                other[1] in (20,175,300) and other!=(mv,band) and version>=152 and receive is True,
                'split input preflight')
    inputs=((mv,band),other or (mv,band))
    raw=key
    term,mask=divmod(key>>24,4)
    if key>>24:
        require(receive is True and version>=139 and 0<=term<=3 and
                (not term or version>=142 and all(not term&(1<<i) or inputs[i][0]<=5000 for i in range(2))),'unsupported coupling or input load')
        key &= 0xffffff
    tag,key=divmod(key,1<<16)
    require(not tag or receive is True and version>=144 and 128<=tag<=208 and tag!=168,
            'unsupported input position')
    pair=tuple(v-4 for v in divmod(tag-128 if tag else 40,9))
    require(all(inputs[i][0]!=5000 or not term&(1<<i) or not pair[i] for i in range(2)),
            '5 Vpp termination requires zero offset')
    family,key=divmod(key,4096)
    record=8<=family<=11
    require(family==0 or (family==14 and version>=159 and receive is True) or
            (record and version>=224 and receive is True),'unknown comparator grid')
    selector,key=divmod(key,1024)
    require(not selector or receive is True and version>=147 and 1<=selector<=3,
            'unsupported hardware hysteresis')
    percent=(0,1,5,10)[selector]
    inner=key>=512
    if record:
        slot=key
        steps=(family-8)*128+slot//8
        require(0<steps<500 and steps%5,'invalid or duplicate record threshold')
        inner=steps<200
    elif family:
        slot=key
        steps=slot//8
        require(1<=steps<=100,'invalid quarter-percent magnitude')
        inner=steps<40
    elif inner:
        slot=key-512
        require(receive is True and version>=136 and 0<=slot<160 and not 4<=slot<8,
                'level reserved for two-edge recording')
        steps=slot//8
    elif 1<=key<=32:
        slot=key-1
        steps=20+10*(slot//8)
    else:
        slot=key-256
        steps=20+slot//8
        require(version>=124 and 20<steps<50 and steps%10!=0,'invalid fine threshold')
    source,rising=slot&1,slot&2==0
    mv,band=inputs[source]
    if family==14:
        require(steps%2 or mv*steps%400,'duplicate integer selector')
    elif not record:
        require(mv*steps%200==0,'fractional legacy threshold')
    numerator=mv*steps*(-1 if slot&4 else 1)
    denominator=2000 if record else 400 if family else 200
    level=numerator/denominator if numerator%denominator else numerator//denominator
    level_uv=numerator*1000//denominator
    require(abs(32*level_uv-pair[source]*mv*1000)<=8000*mv,'level outside selected window')
    if percent:
        delta=(-1 if rising else 1)*8000*percent*mv
        require(max(abs(800*level_uv+delta),abs(800*level_uv-25000*pair[source]*mv+delta))<=220000*mv,
                'rearm level outside selected window')
    factor=mv/1000.
    relative=pair[source]*factor/32
    rows,controls=positions()

    def at(pos,kind='f'):
        return struct.unpack_from('<'+kind,data,pos)[0]

    def lookup(f,args,kind='f'):
        return at(controls[f,tuple(sorted(args.items()))],kind)

    loads=(term&1)+(term>>1)
    commands,delay=21+4*loads,32500+2000*loads
    offsets=[]
    for i,(mv,band) in enumerate(inputs):
        factor=mv/1000.
        def adc(k,kind='f'):
            return at(rows[Key(k,i,4,z,mode,bw,mv)],kind)
        loaded=bool(term&(1<<i))
        z=50 if loaded else HIGH_Z
        mode=AC if loaded and mask&(1<<i) else DC
        bw=500 if loaded and band==300 else band
        slope=lookup(114,{0xb0:2*i,0x40:float(z),0x58:factor})
        mid,span,zero=adc(11,'I'),adc(12),adc(13)
        cap=at(700+12*i if loaded else cap_offset(mv,i),'I')
        require(32<=slope<=2e6 and 8192<=mid<=57344 and cap<=65535 and
                (factor<=span<=1.5*factor if loaded else 0.75*factor<=span<=1.25*factor) and abs(zero)<=factor,'front-end table')
        center=int(mid+zero*slope+0.5)
        require(24576<=center<=40960 and abs(zero+(mid-center)/slope)<=0.001*factor,'invalid center')
        requested=pair[i]*factor/32
        held=int(mid+(zero-requested)*slope+0.5)
        actual=zero+(mid-held)/slope
        require(8192<=held<=57344 and abs(actual-requested)<=.001*factor and
                (not pair[i] or (center-held)*pair[i]>0),'invalid fixed offset')
        center=held
        offsets.append(center)
        wait=30000*(center!=32768)+10000*(cap!=0)
        delay+=2*(2650+wait if loaded else transition_us(mv,wait))
        if term and mask&(1<<i):
            delay-=600
        commands+=2*((center!=32768)+(cap!=0))
        if i==source:
            origin,scale=actual,span
    mv,band=inputs[source]
    factor=mv/1000.
    request=factor*percent/100 if percent else .025*factor
    words,volts=[],[]
    for high in (False,True):
        def control(n):
            return lookup(10,{0x38:source,0x68:n,0x70:10280 if rising else 10171,
                              0x78:10470 if high else 10469},'f' if n else 'I')
        middle,slope=control(0),control(1)
        require(512<=middle<=3584 and 1000<=slope<=5000,'threshold table')
        target=level_uv/1_000_000.
        if rising!=high:
            sign=1 if high else -1
            target+=sign*request
            target+=sign*(scale/slope)*slope*0.0275
        code=int(middle-(origin-target)*(slope/scale)+0.5)
        require(1024<=code<=3072,'threshold code')
        words.append(code)
        volts.append(origin-scale/slope*(middle-code))
    low,high=volts
    margin=(-0.157*factor<=low<high<=0.157*factor if inner else
            low>=0.038*factor if level>0 else high<=-0.038*factor)
    active=level_uv/1_000_000.
    standby=active+(-1 if rising else 1)*(request+.0275*scale)
    if percent:
        tolerance=(.000751 if term&(1<<source) else .0007)*factor
        bound=(.318 if term&(1<<source) else .311)*factor
        require(relative-bound<=low<high<=relative+bound and -bound<=low<high<=bound and
                abs(volts[int(rising)]-active)<=tolerance and abs(volts[int(not rising)]-standby)<=tolerance,
                'hardware rearm level')
    elif term&(1<<source):
        require(relative-.318*factor<=low<high<=relative+.318*factor and
                (inner or (low>0 if level>0 else high<0)) and
                abs(volts[int(rising)]-active)<=.000751*factor and
                abs(volts[int(not rising)]-standby)<=.000751*factor,'loaded thresholds')
    else:
        require(relative-0.311*factor<=low<high<=relative+0.311*factor and margin and
                (not pair[source] or abs(volts[int(not rising)]-standby)<=.0007*factor) and
                abs(volts[int(rising)]-level_uv/1_000_000.)<=0.0007*factor and
                0.044*factor<=high-low<=0.061*factor,'centered thresholds')
    return dict(key=raw,rangeMV=mv,input=source,rising=rising,levelMV=level,offsetDAC=offsets,
                lowDAC=words[0],highDAC=words[1]),volts,commands,delay


def verify(report,data,name,rid,version,mv,*,expected_key=None,band=20):
    m=report['meta']
    require(name in ('A','B') and rid==hex(int(rid,16)) and int(rid,16)>0 and
            type(m) is list and len(m)==16 and all(type(v) is int and 0<=v<1<<64 for v in m) and
            m[:2]==[0x51600000+version-5,int(rid,16)],'report origin')
    lo=[v&0xffffffff for v in m]
    hi=[v>>32 for v in m]
    require(unpack_preset(hi[2],version)==(mv,band),'receiver preset')
    cfg,volts,cmd,delay=settings(data,mv,lo[2],band,version=version)
    if expected_key is not None:
        require(cfg['key']==expected_key,'unexpected selection')
    words=cfg['offsetDAC']+[cfg['lowDAC'],cfg['highDAC']]
    require(m[3]==sum(x<<(16*i) for i,x in enumerate(words)) and
            (lo[4],hi[4],lo[5],lo[7])==(2*cmd+8,delay,0x7d7f,cmd) and hi[5]&0x100==0 and
            6<=hi[6]<=133 and m[14]>>48==m[15]>>48==0,'timing or codes')
    points=[]
    for i in range(6):
        t,raw=hi[8+i],lo[8+i]
        status=(m[14+i//3]>>(16*(i%3)))&65535
        require(t<24000 and 64<=raw<1<<28 and raw%8==0 and not (status&0x100) and
                (not i or (raw>points[-1]['raw'] and t>=points[-1]['us']+2000)),'quiet progress')
        points.append(dict(us=t,raw=raw,status=status))
    require(delay+t<=hi[7]<=1500000 and lo[6]<1<<28 and
            (not lo[6] or (lo[6]>=raw and lo[6]%8==0)),'stop result')
    fields=dict(SenseReady=1,SenseFailure=0,SenseStage=10,SenseFlags=lo[5],SenseReturned=1,
                SenseAt=0,SenseObserved=0,SenseKey=lo[2],SenseRangeMV=mv,SensePointCount=6,
                SensePolls=hi[6],SenseState=5,SenseStopped=1,SenseAfterRecords=0,SenseAfterRaw=lo[6],
                SenseSerialWrites=lo[4],SenseCommands=cmd,SenseWaitUS=delay,SenseElapsedUS=hi[7],
                SenseStatus=hi[5],SenseMask=65535)
    expected=dict(card=name,registryID=rid,meta=m,tableSHA256=sha256(data).hexdigest(),
                  points=points,fields=fields,**cfg)
    for key,voltage in zip(('lowMV','highMV'),volts):
        got=report[key]
        require(type(got) in (int,float) and abs(got-voltage*1000.)<1e-8,'display level')
        expected[key]=got
    require(identical(expected,report),'unexpected centered report fields')
    return dict(**cfg,lowMV=volts[0]*1000,highMV=volts[1]*1000,
                points=points,spanUS=t-points[0]['us'],progressBytes=raw-points[0]['raw'],
                metaSHA256=sha256(struct.pack('<16Q',*m)).hexdigest(),fields=fields)


def verify_binding(root,version,through='live'):
    require(type(version) is int and version>=110,'invalid receiver version')
    p=NativePair(version,Path(root))
    result=trials(root,version,'front-b',pair=p)
    result['frontResponses']=verify_desk_front(p,result)
    result.update(centeredTest=True,centered={},centeredReferenceEvents=0)
    checked=[]
    for name,rid in zip('AB',p.ids):
        phase='sense-'+name.lower()
        old=p.last[name].copy()
        require(old.get('TrimReady')==1 and not any(k.startswith('Sense') for k in old),'predecessor')
        data=validate(p.read(name+'-calibration'),name,rid,p.version)
        report=p.read(name+'-sense')
        require(identical(report,p.read(name+'-sense-cache')),'cache changed')
        info=verify(report,data,name,rid,p.version,old['AnalogRangeMV'],band=old.get('AnalogBandwidthMHz',20))
        p.snapshot(phase,changed=name,aligned=True)
        now=p.last[name]
        extras={k:now[k] for k in ('SenseRXBefore','SenseRXActive','SenseRXAfter','SenseWrites','SenseReads')}
        require(identical(now,dict(old,**info['fields'],**extras)) and
                all(type(v) is int and 0<=v<0xffffffff for v in extras.values()) and
                extras['SenseRXBefore'] in (0,2,0x4000) and
                info['fields']['SenseSerialWrites']<=extras['SenseWrites']<=1872 and
                1<=extras['SenseReads']<=3072,'registry transition')
        checked.append(report)
        result['centered'][name]=dict(info,observations=extras)
        result['independentSnapshots']+=1
        if through==phase:
            return result
    require(through=='live','invalid stop')
    before=p.read('desk-front').copy()
    before['centerChecks']=checked
    require(identical(before,p.read('desk-sense')),'ScopeDesk pair changed')
    return final_checks(p,result)


if __name__=='__main__':
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('root',type=Path)
    ap.add_argument('--version',type=int,required=True)
    ap.add_argument('--through',choices=('sense-a','sense-b','live'),default='live')
    args=ap.parse_args()
    try:
        print(json.dumps(verify_binding(args.root,args.version,args.through),indent=2,allow_nan=False))
    except (ValueError,TypeError,KeyError,IndexError,RuntimeError,OSError,OverflowError,struct.error) as exc:
        ap.error(str(exc))
