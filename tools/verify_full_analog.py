"""Independent, bounded SD200F01 reader. No NI binaries or hardware access."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import struct
import sys

if __package__:
    from .collect_desk import evidence,round_suffix
    from .verify_trim import verify as verify_trim
    from .verify_analog import validate_report,verify_binding as trials, verify_desk_front
    from .verify_calibration import NativePair,final_checks,require,validate
    from .verify_edge_record import event_payload
    from .verify_ring import ALIGN,link,wave_at
else:
    from collect_desk import evidence,round_suffix
    from verify_trim import verify as verify_trim
    from verify_analog import validate_report,verify_binding as trials, verify_desk_front
    from verify_calibration import NativePair,final_checks,require,validate
    from verify_edge_record import event_payload
    from verify_ring import ALIGN,link,wave_at

HEADER=65536
PAGE=500864
FRAME=31296
SLOT=1<<28
SHORT,LONG,STEP=16640,30976,30720
PRE,POST=1280000,1359936
TOTAL=8*(PRE+POST)
COUNT=688
TAIL=TOTAL+128-LONG
ZERO=bytes(FRAME)
WORDS=struct.Struct('<16Q')
BUS=struct.Struct('<64I')


def canonical(obj):
    return json.dumps(obj,sort_keys=True,separators=(',',':'),ensure_ascii=False,allow_nan=False).encode()


def load(data,fixture,session=None):
    require(len(data)==HEADER and data[:8]==b'SD200F01','file type')
    n,=struct.unpack_from('<Q',data,8)
    payload=data[48:48+n]
    require(0<n<=HEADER-48 and not any(data[48+n:]) and sha256(payload).digest()==data[16:48],'header')
    doc=json.loads(payload)
    require(set(doc)=={'source','summary'} and canonical(doc)==payload,'canonical header')
    return validate_source(doc,fixture,session)


def validate_source(doc,fixture,session=None):
    src=doc['source']
    keys={'table','events','source','edge','front'}
    if 'trim' in src:
        keys.add('trim')
    if 'round' in src:
        keys.add('round')
    if not fixture:
        keys.add('bindings')
        ids=src.get('bindings')
        require(type(ids) is list and len(ids)==2 and ids[0]!=ids[1] and
                all(type(x) is str and 0<int(x,16)<1<<64 and hex(int(x,16))==x for x in ids),'bindings')
    require(set(src)==keys and src['source']==('fixture' if fixture else 'directDMA'),'source')
    t=src['table']
    name,rid,version=t['card'],t['registryID'],t['version']
    require(name in ('A','B') and type(rid) is str and hex(int(rid,16))==rid and 0<int(rid,16)<1<<64 and
            type(version) is int and (90 if fixture else 91)<=version<=309,'board')
    if session is not None:
        require(not fixture,'fixtures are not sessions')
        match_session(src,doc['summary'],*session)
    table=validate(t,name,rid,version)
    if 'trim' in src:
        verify_trim(src['trim'],table,name,rid,version)
    front,_=validate_report(src['front'],'front-'+name.lower(),table,rid,version)
    group=src.get('round',{})
    require(type(group) is dict,'malformed round')
    prior_rx=group.get('previousReceiver')
    edge,_=validate_report(src['edge'],'edge-'+name.lower(),table,rid,version,full_rate=True,
                           previous_receiver=prior_rx)
    require(edge.get('rangeMV')==front.get('rangeMV') and edge.get('filterMHz')==front.get('filterMHz'),
            'changed preset during full-rate capture')
    upper,lower=struct.unpack_from('<II',table,8040)
    require(60<=lower<upper<=200,'TDC')
    previous=0
    if version>=101:
        session_round=src.get('round')
        names=('number','previousReference','initialRecords')
        require(type(session_round) is dict and set(session_round)==(set(names) | ({'previousReceiver'} if prior_rx is not None else set())) and
                all(type(x) is int for x in session_round.values()), 'round fields')
        number,previous,done=[session_round[k] for k in names]
        require(prior_rx is None or number>1,'cold receiver carry')
        require((number==1 and previous==done==0) or
                (2<=number<=4 and 0<previous<1<<61 and done in (0,2)), 'round continuity')
        edge['round']=session_round
    else:
        require('round' not in src, 'unexpected round')
    _,events=event_payload(src['events'],repeated_analog=bool(previous))
    if version>=101:
        edge['lastReference']=events[3][-1]
    positions=[]
    for slot in range(2):
        start,ref,stop,tdc,sync=[events[k][slot] for k in (2,3,4,5,7)]
        ticks=ref-start
        require(0<start<ref==sync and (not previous or start>=previous+170001) and
                160000<=ticks<=16*SLOT//64 and 170001<=stop-ticks<=170009 and
                ((tdc>>12)-ref == -19 or 0<=(tdc>>12)-ref<128),'record time')
        previous=ref
        for p in edge['points'][3*slot:-1 if slot else 3]:
            require(p['position']%8==0 and p['position']<=ticks*64,'counter outside open record')
        # A nonzero TDC correction borrows one phase before flooring
        # the quotient. This differs from the rational Swift formula.
        first=(16*ticks+((tdc>>8)&15)-int((tdc&255)>lower))//2-PRE
        require(first>=0,'pretrigger')
        positions.append((first*8,stop*64))
    return doc['summary'],name,int(rid,16),version,positions,edge


def geometry(first,written,window,span=SLOT,pre=PRE):
    base=first//128*128
    if not window:
        logical=base+8*(pre-1024)
        size,skip,keep=SHORT,first-base,16384
    else:
        logical=base+min(TAIL,(window-1)*STEP)
        end=base+min(TAIL,window*STEP) if window<COUNT else first+TOTAL
        size,skip=LONG, first-base if window==1 else 0
        keep=end-logical-skip
    require(0<=skip<128 and keep>0 and keep+skip<=size,'trim geometry')
    pos=logical%span
    extra=pos+size-span
    reads=[(pos,0,size)] if extra<=0 else [(span-size,extra,size-extra),(0,0,extra)]
    origin=logical
    for addr,left,n in reads:
        require(0<=addr<=span-size and not addr%128 and (origin-left)%span==addr and
                max(0,written-span)<=origin-left<=written-size and n>0,'read outside written slot')
        origin+=n
    return logical,size,skip,keep,reads


def shape(payload,source,rising,periodic=None):
    require(len(payload)==TOTAL,'record length')
    for rail in (b'\x00\x80',b'\xc0\x7f'):
        start=payload.find(rail)
        while start>=0 and start%2:
            start=payload.find(rail,start+1)
        require(start<0,'saturation')
    m=4096
    a=struct.unpack('<16384h',payload[:m*8])
    b=struct.unpack('<16384h',payload[-m*8:])
    direction=1 if rising else -1
    x=[sum(a[i::4])//64 for i in range(4)]
    y=[sum(b[i::4])//64 for i in range(4)]
    if periodic is not None:
        require((source,periodic) in ((1,0),(2,1)) and rising, 'pulse column order')
        match=struct.unpack_from('<16384h',payload,2_500_000*8)
        for k in (periodic*2,periodic*2+1):
            y[k]=sum(match[k::4])//64
    delta=[v-u for u,v in zip(x,y)]
    for i,d in enumerate(delta):
        if i//2==source:
            require(x[i]*direction<0<y[i]*direction and 64*m<=d*direction<=576*m and
                    abs(d-delta[i^1])<=32*m,'step direction or amplitude')
        else:
            require(abs(d)<=12*m,'inactive input moved')
    return delta


def verify(file,fixture=False,*,session=None,retain=None):
    summary,name,rid,version,positions,edge=load(file.read(HEADER),fixture,session)
    key=(0x5160f101<<32)|(0x51600000+version-5)
    channel,rising=edge['channel'],edge['rising']
    group=edge.get('round')
    round_words=(group['number'],group['previousReference'],
                 group['initialRecords'] | group.get('previousReceiver',0)<<32) if group else (0,0,0)
    choice=edge.get('triggerChoice',0)
    sections=[] if retain is not None else None
    result=read_pages(file,summary,key,rid,positions,channel,rising,choice,round_words,retain=sections)
    require(not file.read(1),'trailing bytes')
    if retain is not None:
        retain.extend(sections)
    if version>=100:
        result.update(rangeMV=edge['rangeMV'],filterMHz=edge['filterMHz'])
    if version>=101:
        result.update(round=edge['round'],lastReference=edge['lastReference'])
    if version>=102:
        result.update(receiver=edge['receiver'])
        result['mux']=edge['mux']
    return dict(result,triggerInput=channel,rising=rising,levelMV=edge.get('levelMV',0),
                card=name,version=version,fixture=fixture,calibrated=False,sharedTrigger=False,
                physicalChannelsVerified=False,timebaseVerified=False)


def read_pages(file,summary,key,rid,positions,channel,rising,choice,round_words,*,retain=None,readout=None,periodic=None):
    """Check the exact sequence of 53 packets per record from one card."""
    tag=key>>32
    pre=PRE
    window=(tag>>25)&3
    if window:
        tag&=~0x06000000
        local=((tag&~0xf0f00) in (0x5160f003,0x5160f00a,0x5160f00c,0x5160f00e,0x5160e001)
               and channel<2 and choice>0 and 1<=((tag>>8)&15)<=4)
        peer=(((tag&~0xf0f00)==0x5160f008 and 1<=((tag>>8)&15)<=4) or
              (tag&~0x70300) in (0x5160b410,0x5160b470,0x5160b480))
        shared=(peer and (key&0xffffffff)>=0x5160010b and
                ((channel==2 and rising and not choice) or (channel<2 and choice>0)))
        require(window in (1,2) and (key&0xffffffff)>=0x51600108 and not any(round_words)
                and (local or shared), 'single-arm edge wait context')
    series=bool(tag&0x08000000)
    if series:
        tag&=~0x08000000
        number=(tag>>4)&15
        series_depth={0x5160f00e:1,0x5160f003:2,0x5160f00a:4,0x5160f00c:8,0x5160e001:16}.get(tag&~0xf0ff0)
        require(series_depth and len(positions)==series_depth and
                (key&0xffffffff)>=(0x516000a3 if series_depth==2 else 0x51600106) and
                1<=number<=4 and 1<=((tag>>8)&15)<=4 and channel<2 and choice>0,
                'unexpected completed series')
        if number==1:
            require(not any(round_words),'unexpected first capture history')
        else:
            token,prior,rx=round_words
            require(token==number+(choice<<32) and 160000<prior<1<<61 and
                    rx in (0x3c076,0x3c076+(series_depth<<32)),'wrong previous capture')
    hold=(tag>>16)&15
    # Keep both origin bits variable and bit 10 of the shared
    # marker fixed so a local sixteen-record page (b110) stays local.
    fixed_layout={0x5160b410:(4,0x516000c4,3),0x5160b470:(8,0x51600104,2),0x5160b480:(16,0x51600104,0)}
    fixed=tag&~(0x70300 if window else 0x30300)
    if fixed in fixed_layout:
        code=((tag>>8)&15)-4
        depth,api,max_hold=fixed_layout[fixed]
        if window:
            max_hold={4:4,8:2+window,16:1+window}[depth]
        require(0<=code<=3 and 0<=hold<=max_hold and (key&0xffffffff)>=api and
                not series and not any(round_words) and
                ((channel==2 and rising and not choice) or (channel<2 and choice>0)),
                'shared input positions')
        tag=fixed
        if code:
            pre=code*(PRE+POST)//4
    elif hold:
        base=tag&~0xf0ff0
        limit={0x5160f003:4,0x5160f00a:3,0x5160f00c:2}.get(base,0)
        if window and (key&0xffffffff)>=0x51600109:
            # A per-depth table checks the independent time-budget calculation.
            limit={0x5160f003:4,0x5160f00a:4,0x5160f00c:2+window,0x5160e001:1+window}.get(base,0)
        local=key&0xffffffff>=0x516000a2 and 1<=hold<=limit and channel<2 and choice and (series or not any(round_words))
        shared=(base==0x5160f008 and key&0xffffffff>=0x516000ad and 1<=hold<=4 and
                not series and not (tag&0xf0) and not any(round_words) and
                ((channel==2 and rising and not choice) or (channel<2 and choice>0)))
        require(1<=((tag>>8)&15)<=4 and (local or shared),'reference holdoff page context')
        tag&=~0xf0000
    # The 16-record local, comparator and shared-input markers carry
    # the bit in their fixed tag. Only the other modes encode a wait here.
    if tag&0xf0 and tag not in fixed_layout and tag not in (0x5160b110,0x5160b310,0x5160b410,0x5160b420):
        ordinal=(tag>>4)&15
        tag&=~0xf0
        base=tag&~0xf00
        allowed=(base in (0x5160f003,0x5160f00a,0x5160f00c,0x5160f00e) or
                 (base==0x5160e001 and key&0xffffffff>=0x516000e0 and not hold))
        require(1<=ordinal<=4 and key&0xffffffff>=0x5160009c and channel<2 and choice and
                (series or not any(round_words)) and allowed and
                1<=((tag>>8)&15)<=4, 'manual wait page context')
    if (tag&~0xf00)==0x5160e001:
        code=((tag>>8)&15)-1
        require(0<=code<=3 and key&0xffffffff>=0x516000bf and channel<2 and choice>0
                and (series or not any(round_words)),'sixteen-record page context')
        if code:
            pre=code*(PRE+POST)//4
        tag-=code<<8
    if 0x5160f200<=tag<0x5160f500:
        code=(tag>>8)-0x5160f1
        tag-=code<<8
        shared=tag==0x5160f108 and key&0xffffffff>=0x516000a0
        local=tag in (0x5160f103,0x5160f10a,0x5160f10c,0x5160f10e) and key&0xffffffff>=0x51600099 and channel<2 and choice
        require((shared or local) and (series or not any(round_words)),'pre-trigger page context')
        pre=code*(PRE+POST)//4
    multi=tag in (0x5160b104,0x5160b108,0x5160b110)
    count={0x5160f10e:1,0x5160f10a:4,0x5160f10c:8,0x5160e101:16,0x5160b104:4,0x5160b108:8,0x5160b110:16,0x5160b304:4,0x5160b308:8,0x5160b310:16,0x5160b404:4,0x5160b408:8,0x5160b420:16,**{k:v[0] for k,v in fixed_layout.items()}}.get(tag,2)
    require(len(positions)==count and channel in (0,1,2),'page context')
    if fixed in fixed_layout:
        require(count==depth and key>>32==(fixed+(hold<<16)+(code<<8)+(window<<25)), 'shared fixed page key')
    elif tag in (0x5160b404,0x5160b408,0x5160b420):
        api = key & 0xffffffff
        emitter = (type(choice) is int and 1<=choice<=68 and channel==((choice-1)&1) and
                   rising==(((choice-1)&2)==0) and (api>=0x516000fb or choice==33))
        listener = type(choice) is int and (channel,rising,choice)==(2,True,0)
        require(key>>32==tag and api>=(0x516000c3 if count==4 else 0x51600103) and (emitter or listener) and not any(round_words),
                'shared internal analog references')
    elif tag in (0x5160b304,0x5160b308,0x5160b310):
        api = key & 0xffffffff
        require(key>>32==tag and api>=(0x516000b4 if count==4 else 0x516000ea) and type(choice) is int and 1<=choice<=68 and
                channel==((choice-1)&1) and rising==(((choice-1)&2)==0) and
                (api>=0x516000e3 or choice in (33,36)) and not any(round_words),
                'comparator self-test page context')
    elif multi:
        require(key>>32==tag and key&0xffffffff>=(0x516000c0 if count==16 else 0x516000b1) and (channel,rising,choice)==(2,False,0)
                and not any(round_words),'local page context')
    else:
        require(count==2 or (key&0xffffffff>=(0x51600098 if count==1 else 0x51600096) and channel<2 and choice and (series or not any(round_words))),
                'segmented page context')
    span=2*SLOT//count
    shift=8+(count.bit_length()-1)
    digest=sha256()
    steps,hashes=[],[]
    transfers = [] if readout is not None else None
    physical=anchors=seams=splits=peak=duration=retained=waited=0
    for slot,(first,written) in enumerate(positions):
        samples=bytearray()
        base=first//128*128
        anchor=base+8*(pre-1024)
        reference=prior=None
        repeats=[]
        for page in range(53):
            seq=slot*53+page+1
            raw=file.read(PAGE)
            require(len(raw)==PAGE,'truncated page')
            digest.update(raw)
            n=0
            for local in range(page*13,page*13+13):
                number=slot*689+local
                logical,size,skip,keep,reads=geometry(first,written,local,span,pre)
                pieces=bytearray()
                for part,(seek,left,amount) in enumerate(reads):
                    require(n<16,'too many transfers')
                    pos=128+FRAME*n
                    fields=struct.unpack_from('<8Q',raw,pos)
                    expected=(key,rid,seq|(number<<32),part|(len(reads)<<32),logical,
                              seek|(size<<32),skip|(keep<<32),slot|(physical<<32))
                    require(fields==expected,'physical header')
                    proof=BUS.unpack_from(raw,pos+64)
                    elapsed=link(proof[:32],'full',size=size)
                    joint_window=(size==LONG and key>>32==0x5160b404 and key&0xffffffff>=0x51600110)
                    waited+=wave_at(proof[:32],proof[32:],1|(slot<<8)|(seek//128<<shift),'full',
                                    size=size,joint_window=joint_window) is not None
                    if transfers is not None:
                        # Link elapsed includes mapping, transfer, cleanup and data checks.
                        # BME time is a subset. The physical size includes discarded overlap.
                        transfers.append((size, proof[6], elapsed))
                    duration+=elapsed
                    peak=max(peak,elapsed)
                    data=raw[pos+320:pos+320+size]
                    require(not any(raw[pos+320+size:pos+FRAME]) and data!=data[:2]*(size//2) and
                            not data[::2].translate(ALIGN).strip(b'\0'),'ADC encoding or padding')
                    if len(reads)>1:
                        repeats.append((logical+len(pieces)-left-first,data))
                    pieces+=data[left:left+amount]
                    physical+=1
                    n+=1
                splits+=len(reads)-1
                require(len(pieces)==size,'logical payload')
                if not local:
                    reference=pieces
                    continue
                if prior is not None:
                    overlap=256 if local<COUNT else 16256
                    require(pieces[:overlap]==prior[-overlap:],'overlap')
                    seams+=1
                prior=pieces
                require(logical+skip==first+len(samples),'record gap')
                samples+=pieces[skip:skip+keep]
                retained+=keep
            require(WORDS.unpack_from(raw)==(key,rid,seq,n,seq*13,physical,retained,peak,duration,
                    int(seq==53*count),channel,int(rising),choice,*round_words) and
                    raw[128+FRAME*n:]==ZERO*(16-n),'receipt or spare frames')
        offset=anchor-first
        require(0<=offset<=TOTAL-SHORT and len(samples)==TOTAL and
                samples[offset:offset+SHORT]==reference,'whole witness')
        anchors+=1
        require(len(repeats)<=6 and anchors==slot+1,'split count')
        for origin,part in repeats:
            a,b=max(0,origin),min(TOTAL,origin+len(part))
            require(a<b and part[a-origin:b-origin]==samples[a:b],'discarded split samples')
        # Only fixed-bias receivers lack an injected step. The local
        # reference reserves channel 2 and has no analog trigger metadata.
        if key>>32==0x5160f107 or multi:
            require((channel,rising,choice)==(2,False,0),'unexpected comparator on local reference')
            if any(round_words):
                token,prior,restore=round_words
                require(key&0xffffffff>=0x51600080 and 2<=token&0xffffffff<=4 and 0<token>>32<1<<32 and
                        160000<prior<1<<61 and restore in (0x3c076,0x20003c076),'local pair page context')
        elif tag==0x5160f108 or tag in fixed_layout:
            require(key&0xffffffff>=0x5160008a and not any(round_words) and
                    ((channel==2 and rising and not choice) or (channel<2 and choice>0)),
                    'shared fixed reference page context')
        elif tag not in (0x5160e101,0x5160f103,0x5160f10a,0x5160f10c,0x5160f10e):
            steps.append(shape(samples,channel,rising,periodic))
        hashes.append(sha256(samples).hexdigest())
        if retain is not None:
            retain.append(bytes(samples))
    result=dict(pages=53*count,physicalReads=physical,splitWindows=splits,seams=seams,anchors=anchors,
                retainedBytes=retained,longestMasterUS=peak,totalMasterUS=duration,deltas=steps,
                dataSHA256=hashes,bodySHA256=digest.hexdigest())
    if choice:
        result.update(triggerChoice=choice)
    if waited:
        result['waitedSeeks']=waited
    require(seams==687*count and canonical(result)==canonical(summary),'waveform summary')
    if readout is not None:
        readout.extend(transfers)
    return result


def match_session(src,summary,p,name,bindings):
    require(src['source']=='directDMA' and src['table']['card']==name and
            src['table']['version']==p.version and src['bindings']==bindings,'wrong acquisition or binding')
    for key in ('table','front'):
        suffix='calibration' if key=='table' else key
        require(canonical(src[key])==canonical(p.read(name+'-'+suffix)),suffix+' changed')
    if hasattr(p,'last'):
        require(('trim' in src)==(p.last[name].get('TrimReady')==1),'ADC evidence missing or unexpected')
    if 'trim' in src:
        require(canonical(src['trim'])==canonical(p.read(name+'-adc-trim')),'ADC readback changed')
    info=src.get('round',{})
    require(type(info) is dict,'invalid round')
    suffix=round_suffix(p.version,True,info.get('number',1))
    require(canonical(summary)==canonical(p.read(name+'-full'+suffix)),'receipt changed')


def fast_fields(channel,transfers,choice=None,round_no=None,last=None):
    rising=1-channel
    extra={}
    if round_no is not None:
        require(type(round_no) is int and 1<=round_no<=4 and type(last) is int and 0<last<1<<61,'round')
        extra.update(FastRound=round_no,FastLastLo=last&0xffffffff,FastLastHi=last>>32)
    if choice is not None:
        require(type(choice) is int and 1<=choice<=68,'invalid trigger choice')
        channel=(choice-1)&1
        rising=int((choice-1)&2==0)
        extra['FastChoice']=choice
    require(type(transfers) is int and 1378<=transfers<=1384,'transfer count')
    return dict(FastPhase=4,FastFailure=0,FastReadFailure=0,FastStage=10,FastControl=0,
                FastInput=channel,FastRising=rising,FastRestored=1,FastRetained=0,
                FastEventFailure=0,FastEventBytes=80,FastTags=188,FastPages=106,
                FastFrames=1378,FastTransfers=transfers,FastReady=1,**extra)


def verify_reverse_stop(root):
    """Audit the v94 A0 control stop before DMA, preserving its first failure."""
    p=NativePair(94, Path(root))
    result=trials(root,94,'front-b',pair=p)
    observed=dict(FastChoice=33,FastInput=0,FastRising=1,FastPhase=5,FastFailure=3,
                  FastControl=16,FastControlFlags=0x7c7f,FastStage=7,FastControlPoints=6,
                  FastControlWrites=95,FastControlAt=0x201f8,FastEventFailure=28,
                  FastEventAt=0x22a4,FastEventStage=13,FastEventFlags=0xc0)
    for key in ('Seek','LinkFlags','Slot','LinkAt','Restored','ReadFailure',
                'LinkStage','Attempt','Retained','WaveFlags','EventBytes','Tags','Frames',
                'Ready','Pages','Transfers','LinkFailure','MasterUS'):
        observed['Fast'+key]=0
    require(not p.last['A'].keys() & observed.keys(),'prior fast state')
    p.last['A']=dict(p.last['A'],**observed)
    p.snapshot('full-a',aligned=True)
    folder=p.root/(p.prefix+'fast')
    require(p.path('A-full').read_bytes()==b'' and not p.path('B-full').exists()
            and folder.is_dir() and not any(folder.iterdir()),'unexpected full-rate output')
    result['independentSnapshots']+=1
    result['analog']['full-a']=observed
    result.update(stoppedAt='full-a',failure='reverseControlState',analogTestBusMaster=False,
                  analogWaveformDMA=False,reverseStateValueRecorded=False,
                  pciCommands=[p.last[n]['PCICommand'] for n in 'AB'])
    return result


FULL_STAGES=tuple(f'full-{n}{s}' for s in ('','-2','-3','-4') for n in 'ab')


def round_count(p,through):
    require(through=='live' or through in FULL_STAGES,'unknown acquisition stage')
    if through!='live':
        count=1+FULL_STAGES.index(through)//2
        round_suffix(p.version,True,count)
        return count
    count=1
    if p.version>=101:
        for n in range(2,5):
            suffix=round_suffix(p.version,True,n)
            folder=p.path('fast'+suffix,'')
            if (folder.exists() or folder.is_symlink() or
                any(p.path(k+suffix).exists() for k in ('A-desk','B-desk','A-full','B-full','full-a','full-b'))):
                require(n==count+1 and folder.is_dir() and not folder.is_symlink(),'missing round directory')
                count=n
    return count


def append_round(p,result,bindings,name,number):
    suffix=round_suffix(p.version,True,number)
    key='full-'+name.lower()+suffix
    folder=p.path('fast'+suffix,'')
    with (folder/(name+'.pxfast')).open('rb') as f:
        report=verify(f,session=(p,name,bindings))
    if p.version>=95:
        report['scopeDesk']=evidence(p,name,True,number)
    require(report['card']==name and report['version']==p.version,'full-rate acquisition identity')
    last=p.last[name]
    if number==1:
        require(not any(k.startswith('Fast') for k in last),'unexpected earlier acquisition')
    if p.version>=101:
        previous=(last['FastLastHi']<<32 | last['FastLastLo']) if number>1 else 0
        require(last.get('FastRound',0)==number-1 and report['round']['number']==number and
                report['round']['previousReference']==previous,'full-rate sequence discontinuity')
    if p.version>=102 and number>1:
        previous_key='full-'+name.lower()+round_suffix(p.version,True,number-1)
        old=result['analog'][previous_key]
        rx=old['receiver'][-1] if old['receiver'][-1]==0x3c076 and old['mux'][-1]==0 else None
        require(report['round'].get('previousReceiver')==rx,'prior receiver mismatch')
    p.last[name]=dict(last,**fast_fields('AB'.index(name),report['physicalReads'],report.get('triggerChoice'),
                                        report.get('round',{}).get('number'),report.get('lastReference')))
    p.snapshot(key,aligned=True)
    result['analog'][key]=report
    result['independentSnapshots']+=1
    return key


def reverse_stop_midrange(p, result):
    """The second completion arrived during the second return step."""
    attempt={105:2,110:3}.get(p.version,1)
    suffix=round_suffix(p.version,True,attempt)
    key="full-a"+suffix
    require(p.version in (103,104,105,110) and [p.last[n]['AnalogRangeMV'] for n in 'AB']==[2000,5000],
            'unexpected reverse trial')
    observed=dict(FastChoice=33,FastInput=0,FastRising=1,FastRound=1,FastPhase=5,FastFailure=3,
                  FastControl=16,FastControlAt=0x201f8,FastControlFlags=0x7c7f,FastStage=7,
                  FastControlValue=0xc03,FastControlPoints=7,FastControlWrites=108,
                  FastEventFailure=28,FastEventAt=0x22a4,FastEventStage=13,FastEventFlags=0xc0,
                  FastPCIRestored=1,FastFrontReturned=1,FastBeforeRX=2)
    for field in ('Seek','LinkFlags','Slot','LinkAt','Restored','ReadFailure','LinkStage','Attempt',
                  'Retained','WaveFlags','EventBytes','Tags','Frames','Ready','Pages','Transfers',
                  'LinkFailure','MasterUS','LastLo','LastHi','PriorRX','BeforeTX','BeforeMux'):
        observed['Fast'+field]=0
    elapsed,positions={
        103:((1110,3682,36245,69350,71955,105007,138120),
             (10656832,36371392,362020864,315944256,341985152,672526144,0)),
        104:((1104,3430,35505,66542,68891,100942,133029),
             (10598272,33856896,354622656,295308736,318793024,639317952,0)),
        105:((1120,3724,36795,69854,72306,105333,138391),
             (10760064,36801856,367513664,315414400,339935936,670218880,0)),
        110:((1102,3715,36793,68221,70832,103821,136880),
             (10577216,36706304,367497984,299154112,325267008,655166272,0))
    }[p.version]
    for i,(us,position) in enumerate(zip(elapsed,positions)):
        fields=dict(State=10 if i==6 else 5,Status=0xc03,US=us,Position=position,
                    Done=0 if i<3 else 1 if i<6 else 2)
        observed.update({f'FastPoint{i}{k}':v for k,v in fields.items()})
    if attempt==1:
        require(not p.last['A'].keys() & observed.keys(),'prior full-rate state')
    else:
        previous=result['analog']['full-a'+round_suffix(p.version,True,attempt-1)]
        prior=previous['lastReference']
        require(p.last['A']['FastRound']==p.last['B']['FastRound']==attempt-1 and
                previous['receiver'][-1]==0x3c076,'prior round missing')
        observed.update(FastRound=attempt,FastInput=1,FastChoice=50,FastLastLo=prior&0xffffffff,
                        FastLastHi=prior>>32,FastBeforeRX=0x3c076,FastPriorRX=0x3c076)
        if attempt==3:
            observed.update(FastInput=0,FastRising=0,FastChoice=19)
    p.last['A']=dict(p.last['A'],**observed)
    p.snapshot(key,aligned=True)
    require(p.path('A-desk'+suffix).read_bytes()==b'', 'unexpected receipt after reverse stop')
    for n in range(attempt,5):
        suffix=round_suffix(p.version,True,n)
        folder=p.path('fast'+suffix,'')
        require(not folder.exists() and not folder.is_symlink(),'recording after reverse stop')
        for k in ('A-full','B-full','B-desk','full-b','host-full-b','desk-full',
                  *(('A-desk','full-a','host-full-a') if n>attempt else ())):
            require(not p.path(k+suffix).exists(),'later acquisition after reverse stop')
    for k in ('A-recheck-both','B-recheck-both','preflight','both','live'):
        require(not p.path(k).exists(),'operation after stop')
    result['independentSnapshots']+=1
    if attempt==1:
        result['analog'][key]=observed
        result.update(analogTestBusMaster=False,analogWaveformDMA=False)
    else:
        result.update(failedAttempt=observed,failedAttemptBusMaster=False,failedAttemptWaveformDMA=False)
    result.update(stoppedAt=key,failure='unexpectedSecondCompletionDuringReverse',
                  completedRounds=attempt-1,
                  pciCommands=[p.last[n]['PCICommand'] for n in 'AB'])
    return result


def rearm_stop(p,result):
    # v101 accepted both files from the first pass. On A's next request
    # the receiver triplet failed the cold predicate. Its values were
    # not published, so this evidence cannot identify which field failed.
    prior=result['analog']['full-a']['lastReference']
    observed=dict(FastChoice=50,FastInput=1,FastRising=1,FastRound=2,FastPhase=5,FastFailure=3,
                  FastControl=5,FastControlAt=0x20b1c,FastControlFlags=0x4003,FastStage=1,
                  FastEventFailure=28,FastEventAt=0x26904,FastEventStage=13,FastEventFlags=0xc0,
                  FastLastLo=prior&0xffffffff,FastLastHi=prior>>32,FastPCIRestored=1)
    for field in ('Seek','LinkFlags','Slot','LinkAt','Restored','ReadFailure','LinkStage','Attempt',
                  'Retained','WaveFlags','EventBytes','Tags','Frames','Ready','Pages','Transfers',
                  'LinkFailure','MasterUS','ControlWrites','ControlPoints','FrontReturned'):
        observed['Fast'+field]=0
    require(p.last['A']['FastRound']==p.last['B']['FastRound']==1,'previous round missing')
    p.last['A']=dict(p.last['A'],**observed)
    p.snapshot('full-a-2',aligned=True)
    require(p.path('A-desk-2').read_bytes()==b'', 'unexpected receipt after failed rearm')
    for n in range(2,5):
        tag=f'-{n}'
        folder=p.path('fast'+tag,'')
        require(not folder.exists() and not folder.is_symlink(),'waveform after failed rearm')
        for k in ('A-full','B-full','B-desk','full-b','host-full-b','desk-full',
                  *(('A-desk','full-a','host-full-a') if n>2 else ())):
            require(not p.path(k+tag).exists(),'unexpected later step')
    for k in ('A-recheck-both','B-recheck-both','preflight','both','live'):
        require(not p.path(k).exists(),'operation after stop')
    result['independentSnapshots']+=1
    result.update(stoppedAt='full-a-2',failure='rearmRoutePreflight',completedRounds=1,
                  failedAttempt=observed,receiverReadingsRecorded=False,
                  pciCommands=[p.last[k]['PCICommand'] for k in 'AB'])
    return result


def verify_binding(root,version,through='live'):
    require(version in (91,92,93,94,95,96,97,98,99,100,101,102,103,104,105,106,107,108,109,110,111,112,113,114,115,116,117,118,119,120,121,122,123,124,125,126,127,128,129,130,131,132,133,134,135,136,137,138,139,140,141,142,143,144,145,146,147,148,149,150,151,152,153,154,155,156,157,158,159,160,161,162,163,164,165,166,167,168,169,170,171,172,173,174,175,176,177,178,179,180,181,182,183,184,185,186,187,188,189,190,191,192,193,194,195,196,197,198,199,200,201,202,203,204,205,206,207,208,209,210,211,212,213,214,215,216,217,218,219,220,221,222,223,224,225,226,227,228,229,230,231,232,233,234,235,236,237,238,239,240,241,242,243,244,245,246,247,248,249,250,251,252,253,254,255,256,257,258,259,260,261,262,263,264,265,266,267,268,269,270,271,272,273,274,275,276,277,278,279,280,281,282,283,284,285,286,287,288,289,290,291,292,293,294,295,296,297,298,299,300,301,302,303,304,305,306,307,308,309),'session type')
    p=NativePair(version,Path(root))
    stopped=version in (101,105) and through in ('live','full-a-2')
    stop_third=version==110 and through in ('live','full-a-3')
    count=2 if stop_third else 1 if stopped else round_count(p,through)
    result=trials(root,version,'front-b',pair=p)
    if version>=97:
        result['frontResponses']=verify_desk_front(p,result)
    if version in (103,104) and through in ('live','full-a'):
        return reverse_stop_midrange(p,result)
    manifest=p.log('prepared')
    bindings=[hex(manifest['bindings'][k]) for k in 'AB']
    result.update(analogTestBusMaster=True,analogWaveformDMA=True,analogFullRate=True)
    for number in range(1,count+1):
        for name in 'AB':
            if append_round(p,result,bindings,name,number)==through:
                return result
    if stop_third or (stopped and version==105):
        return reverse_stop_midrange(p,result)
    return rearm_stop(p,result) if stopped else final_checks(p,result)


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('files',type=Path,nargs='+')
    parser.add_argument('--fixture',action='store_true',help='require synthetic test data')
    parser.add_argument('--version',type=int,help='verify a dual-card session directory')
    parser.add_argument('--through',choices=FULL_STAGES+('live',),default='live')
    args=parser.parse_args()
    if args.version is not None and (len(args.files)!=1 or args.fixture):
        parser.error('session validation requires one directory and live evidence')
    if args.version is None and args.through!='live':
        parser.error('--through requires --version')
    try:
        for path in args.files:
            if args.version is not None:
                print(json.dumps(verify_binding(path,args.version,args.through),indent=2))
                continue
            with path.open('rb') as f:
                print(json.dumps(verify(f,args.fixture),sort_keys=True))
    except (ValueError,KeyError,TypeError,OverflowError,RecursionError,OSError,struct.error) as error:
        sys.exit('Invalid full-rate capture: '+str(error))

