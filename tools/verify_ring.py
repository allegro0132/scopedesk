"""Audit a v83 recording incrementally, without IOKit or the Swift decoder."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
from struct import Struct
import sys

if __package__:
    from .verify_native import NativePair
    from .verify_session import check,require
else:
    from verify_native import NativePair
    from verify_session import check,require

HEADER,STEP,OVERLAP,GUARD=16384,30720,256,4096
SIZE=STEP+OVERLAP
FRAME=SIZE+320+16
DOUBLE_SIZE=2*STEP+OVERLAP
DOUBLE_LIMIT=326
BULK_SIZE=16*STEP+OVERLAP
LARGE_SIZE=64*STEP+OVERLAP
EIGHT_SIZE=256*STEP+OVERLAP
STOPPED_PAIR_SIZE=7040256
# Each R03 through R06 physical limit identifies one period (ns).
FAST_PERIOD={163:100,204:80,255:64,407:40}
STANDARD_TURNS={655:100,817:80,1021:64,1634:40}
LARGE_PERIOD={518:32,691:24,829:20,1039:16}
EIGHT_PERIOD={108:40,219:20,276:16,91:12}
TURN_PERIOD={**STANDARD_TURNS,**LARGE_PERIOD,**EIGHT_PERIOD}
BULK_PERIOD={**FAST_PERIOD,**TURN_PERIOD}
TURN_DEADLINE=4_480_000


def bulk_seconds(limit):
    # The D15 profile crosses two slot boundaries within one second.
    return 4 if limit in TURN_PERIOD and limit != 91 else 1


def turn_deadline(limit):
    if limit == 91:
        return 1_200_000
    return 4_240_000 if limit in (1039,276) else TURN_DEADLINE


def bulk_size(limit):
    return EIGHT_SIZE if limit in EIGHT_PERIOD else LARGE_SIZE if limit in LARGE_PERIOD else BULK_SIZE


def bulk_version(limit):
    return 289 if limit == 91 else 287 if limit in EIGHT_PERIOD else 285 if limit in LARGE_PERIOD else 283 if limit in TURN_PERIOD else 281


FIXED=Struct('<80I')
TAIL=Struct('<QQ')
LIMITS={6:782,9:586,15:391,5:3256,1:652,2:1303,12:7813,3:1303,18:7813,4:1042,10:2605,30:7813,45:11722,180:46890,900:46890,8:1042,60:7813,16:1042,120:7813,20:1042,150:7813,40:1042,300:7813}
PERIOD_NS={6:2000,9:4000,15:10000,5:400,1:400,2:400,12:400,3:600,18:600,4:1000,10:1000,30:1000,45:1000,180:1000,900:5000,8:2000,60:2000,
           16:4000,120:4000,20:5000,150:5000,40:10000,300:10000}
SPAN,DEADLINE=1<<28,32000000
ALIGN=bytes(i&63 for i in range(256))


# Physical reads include a duplicated tail and head. Build the five
# transitions directly from the byte boundaries in the logical waveform.
FLOW_PROFILES={45:(184,384000000,48000000),180:(186,1536000000,192000000),
               900:(186,1536000000,960000000)}
FLOW_EDGES=tuple((lap*SPAN//STEP+3*(lap-1),lap*SPAN) for lap in range(1,6))
FLOW_PARTS={i+j:(j,pos) for i,pos in FLOW_EDGES for j in range(4)}
TURN_EDGES=tuple((lap*SPAN//(16*STEP)+3*(lap-1),lap*SPAN) for lap in (1,2))
TURN_PARTS={i+j:(j,pos) for i,pos in TURN_EDGES for j in range(4)}
LARGE_EDGES=tuple((lap*SPAN//(64*STEP)+3*(lap-1),lap*SPAN) for lap in range(1,8))
LARGE_PARTS={i+j:(j,pos) for i,pos in LARGE_EDGES for j in range(4)}
EIGHT_EDGES=tuple((lap*SPAN//(256*STEP)+3*(lap-1),lap*SPAN) for lap in range(1,8))
EIGHT_PARTS={i+j:(j,pos) for i,pos in EIGHT_EDGES for j in range(4)}


def boundaries(stride):
    if stride==256*STEP:
        return EIGHT_EDGES,EIGHT_PARTS
    if stride==64*STEP:
        return LARGE_EDGES,LARGE_PARTS
    if stride==16*STEP:
        return TURN_EDGES,TURN_PARTS
    return FLOW_EDGES,FLOW_PARTS


def flow_limits(seconds):
    return FLOW_PROFILES.get(seconds,(0,SPAN,DEADLINE*PERIOD_NS[seconds]//1000))


# Checked registers are specific to the conditioned front-end path.
# Verify the order independently of the Swift and C selector logic.
CLOCK_LIMITS={LIMITS[s]:s for s in (5,6,9,15)}
SLOW_SWEEP=(6,)*4+(9,)*4+(15,)*4


def check_clock_point(seconds, ordinal):
    if seconds==5:
        require(1<=ordinal<=4,'wrong fast-clock trial')
    else:
        require(1<=ordinal<=len(SLOW_SWEEP) and SLOW_SWEEP[ordinal-1]==seconds,
                'wrong clock sweep order')
    return (0,141,171,0)[(ordinal-1)%4]


def check_clock_state(row, seconds, ordinal):
    tag = check_clock_point(seconds, ordinal)
    divider = PERIOD_NS[seconds]*5//4
    check(row, 'clock receipt', RingRound=ordinal, RingClosed=ordinal, RingSource=4,
          RingLimit=LIMITS[seconds], StreamDivisor=divider, StreamClockSteps=31,
          StreamClockRatio=0x02000000 | divider, RingFrontKey=10000 + (tag<<16))


def bulk_clock(report, state):
    """Recover the active method and preview range from a checked R03 through R06 stream."""
    limit = state.get("RingLimit")
    selectors = {163:49,204:50,255:51,407:52,655:53,817:54,1021:55,1634:56,518:57,691:58,829:59,1039:60,108:61,219:62,276:63,91:64}
    require(limit in selectors and state.get("RingWindowBytes")==bulk_size(limit) and
            report["probeVersion"]>=bulk_version(limit) and report["seconds"]==bulk_seconds(limit) and
            state.get("RingFrontKey")==1000 and state.get("RingSource")==4 and
            not {"pairedArm","sharedStart"}.intersection(report) and
            not {"RingFrontStepTag","RingFrontEdgeTag","RingFrontGate","RingDuo"}.intersection(state),
            "unexpected bulk clock mode")
    divider = BULK_PERIOD[limit]*5//4
    n = report["stats"]["frames"]
    require(1<=n<=limit and n==state.get("StreamCompleted") and state.get("StreamDivisor")==divider and
            state.get("StreamClockSteps")==31 and state.get("StreamClockRatio")==0x02000000|divider and
            state.get("RingEarly")==int(n<limit), "incomplete bulk clock receipt")

    stride=bulk_size(limit)-OVERLAP
    edges,_=boundaries(stride)

    def logical(k):
        require(not any(edge<k<edge+4 for edge,_ in edges), "partial turn in preview")
        return (k-3*sum(k>=edge+4 for edge,_ in edges))*(stride//STEP)

    count=logical(n)
    require(count*STEP==report["stats"]["retainedBytes"], "wrong bulk preview size")
    return selectors[limit],divider,count,logical(limit)


def completed_turn(position, expected=None):
    """Check the retained geometry or infer a clock family from an untagged stop."""
    if type(position) is not int or position % 64:
        return None
    for limit,period in TURN_PERIOD.items():
        if expected is not None and limit != expected:
            continue
        stride = bulk_size(limit)-OVERLAP
        ns = stride//8*period
        blocks = (bulk_seconds(limit)*1_000_000_000 + ns - 1)//ns
        if blocks*stride+OVERLAP+64+GUARD <= position < 8000*turn_deadline(limit)//period:
            return limit
    return None


def check_stream_order(old,first,seconds,step=False,*,passive=False,wide=False,bulk=None):
    require((not old.get("RingRound") or (old.get("RingLimit") in BULK_PERIOD)==(bulk is not None)) and
            (first is None or (first.get("RingLimit") in BULK_PERIOD)==(bulk is not None)), "mixed bulk capture")
    if bulk is not None:
        prior = old.get("RingLimit")
        if prior in TURN_PERIOD:
            require(bulk in TURN_PERIOD and old.get('RingEarly')==0 and
                    old.get("StreamCompleted")==prior and completed_turn(old.get("StreamStable"),prior)==prior and
                    old.get("RingClosed")==old.get("RingRound") and 1<=old.get("RingRound",0)<16,
                    "previous turn incomplete")
        if first is not None:
            target = prior if prior in TURN_PERIOD else None
            require(completed_turn(first.get("RingPrevious"),target)==target,
                    "different prior turn rate")
        require(bulk in BULK_PERIOD and seconds==bulk_seconds(bulk) and
                not (step or passive or wide) and
                (first is None or (first.get("RingWindowBytes")==bulk_size(bulk) and first.get("RingLimit")==bulk and
                 first.get("RingRound")==old.get("RingRound",0)+1 and first.get("RingFrontKey")==1000 and
                 first.get("StreamDivisor")==BULK_PERIOD[bulk]*5//4)), "bulk order or clock")
    require(old.get('RingLimit')!=DOUBLE_LIMIT and (first is None or
            (first.get('RingLimit')==DOUBLE_LIMIT)==wide),'mixed or repeated wide capture')
    if wide:
        require(seconds==1 and not old.get('RingRound') and not (step or passive) and
                (first is None or (first.get('RingWindowBytes')==DOUBLE_SIZE and
                 first.get('RingRound')==1 and first.get('RingFrontKey')==1000)),'wide stream order')
    require(not (step and passive) and not old.keys()&{'RingFrontStepTag','RingFrontEdgeTag'} and
            (not (step or passive) or ((seconds==40 or (seconds==20 and passive)) and not old.get('RingRound'))) and
            (not passive or first is None or (first.get('StreamDivisor')==(6250 if seconds==20 else 12500)
              and first.get('RingLimit')==1042 and type(first.get('RingFrontEdgeTag')) is int and
              ((first['RingFrontEdgeTag']>>28 in (4,7))==(seconds==20)))) and
            (first is None or (step==('RingFrontStepTag' in first) and
                               passive==('RingFrontEdgeTag' in first))), 'unpaired or repeated edge recording')
    # In a circular round B must select precisely A's length and rate.
    # A second round is impossible even for an early stop before turn 1.
    timing=seconds in CLOCK_LIMITS.values()
    prior=old.get('RingRound',0)
    if prior or old.get('RingLimit') in CLOCK_LIMITS:
        prev=CLOCK_LIMITS.get(old.get('RingLimit'))
        require(timing==(prev is not None),'mixed timing and ordinary recordings')
        if timing:
            require((seconds==5)==(prev==5),'clock predecessor')
            check_clock_state(old,prev,prior)
    if timing:
        check_clock_point(seconds,prior+1)
    if first is not None:
        require(timing==(first.get('RingLimit') in CLOCK_LIMITS),'unpaired timing check')
        if timing:
            check_clock_state(first,seconds,prior+1)
    circular=seconds in FLOW_PROFILES
    limits={LIMITS[s] for s in FLOW_PROFILES}
    require(old.get('RingLimit') not in limits and (not circular or not old.get('RingRound',0)),
            'circular recording reused')
    if first is not None and (circular or first.get('RingLimit') in limits):
        require(circular and first.get('RingLimit')==LIMITS[seconds] and
                first.get('StreamDivisor')==PERIOD_NS[seconds]*5//4,'mismatched circular profiles')


def physical_start(i,circular,stride=STEP):
    if not circular:
        return i*stride
    edges,parts=boundaries(stride)
    if i in parts:
        part,boundary=parts[i]
        return boundary-stride-OVERLAP if part<2 else boundary
    return (i-3*sum(i>=edge+4 for edge,_ in edges))*stride


def logical_block(i,circular,codes,carry,stride=STEP):
    _,parts=boundaries(stride)
    if not circular or i not in parts:
        require(not carry,'pending circular prefix')
        return codes[:stride],b''
    part,boundary=parts[i]
    tail=boundary%stride
    require(len(carry)==(tail if part>=2 else 0),'missing or extra circular prefix')
    if part==1:
        return b'',codes[-tail:]
    if part==3:
        return carry+codes[:stride-tail],b''
    return b'',carry


def pairs(v):
    require(len(v)==16 and all(type(x) is int and 0<=x<1<<64 for x in v),'expected 16 unsigned words')
    return [(x&0xffffffff,x>>32) for x in v]


def point(words,deadline=DEADLINE,ceiling=SPAN):
    a,b,c,d,e,f=words
    require(a<=b<deadline and 64<=c<ceiling-GUARD and d==0 and e==5 and not f&256,'pending record')
    return a,b,c,f


def link(d,tag,*,size=SIZE,engine=1,repeated_analog=False,routed=False,repeated_local=False,records=2,repeated_listener=False,pair_buffer=False):
    # Engine 1 waveform or engine 2 event readout. Status, BME, buffer integrity, stopped masks, finite count,
    # fetched link and PCI restoration must all agree on every window.
    require(type(records) is int and (records==2 or
            (records in (1,4,8,16) and engine==2 and not repeated_local and
             (not routed or (records in (4,8,16) and not repeated_analog)))),tag+" segment count")
    require(not repeated_local or routed,tag+" local replay")
    require(not repeated_listener or (routed and not repeated_local and not repeated_analog and
            records==4 and engine==2 and size==128),tag+" joint receiver")
    require(not pair_buffer or (engine==1 and records==2 and not routed and size==STOPPED_PAIR_SIZE),tag+' pair buffer')
    if routed:
        require(engine==2 and size==32*records and not repeated_analog,tag+' routed event size')
    else:
        require((engine==1 and (pair_buffer or size in (SIZE,16640,DOUBLE_SIZE,BULK_SIZE,LARGE_SIZE,EIGHT_SIZE))) or (engine==2 and size==40*records),tag+' engine/size')
    minimum, writes=(200,(79,81)) if engine==1 else (232,(73,75))
    require(d[:6]==(0,12,0xeff,1,3,3) and d[8]>=minimum and d[9] in writes
            and d[10:14]==(0,0,65535,65535) and d[14]&0x0e008003==2 and not d[15]
            and d[22:24]==(size,0) and not any(d[30:]) and d[7]<50000 and d[7]<=d[6]
            and all(i&~0x40000==0x402 for i in d[24:26]) and (engine==1 or d[24]==0x40402 or repeated_analog and engine==2 and size==40*records or repeated_local and engine==2 and size==64 or repeated_listener)
            and 1<=d[28]<=2048 and 1<=d[29]<=2048,tag+' link')
    evidence=d[26]
    require(1<=evidence<=1023 and not d[27] and evidence&0x202!=2 and evidence&0x41!=1
            and all(bin(evidence&mask).count('1')<=1 for mask in (0x94,0x128))
            and (evidence&2 or evidence&48==48 or evidence&0x4d==0x4d),tag+' fetch')
    states=d[17:22:2]
    require([n&3 for n in d[16:22:2]]==[2,1,2] and all(x&0xfff==engine for x in states)
            and all(x&0xc008000==0 for x in states[:2]) and states[2]&0x8008000==0x8000
            and (not evidence&64 or states[1]&0x4000) and (not evidence&1 or not states[0]&0x4000),
            tag+' engine')
    return d[7]


def wave(d,w,index,tag):
    wave_at(d,w,1|(index*STEP//128<<9),tag)


def wave_at(d,w,expected,tag,*,size=SIZE,ring_version=0,joint_window=False,completed_buffer=False):
    polls=w[12]&0x7fff
    deferred=bool(w[12]&0x8000)
    require(not completed_buffer or (size in (BULK_SIZE,STOPPED_PAIR_SIZE) and not ring_version and not joint_window),tag+' completed Buffer context')
    require(not joint_window or (size==SIZE and not ring_version),tag+' joint seek context')
    can_wait = joint_window or (ring_version>=220 and size in (SIZE,DOUBLE_SIZE,BULK_SIZE,LARGE_SIZE,EIGHT_SIZE))
    require(not deferred or (can_wait and polls>=2), tag+' deferred seek')
    require(size in (SIZE,16640) or (size==DOUBLE_SIZE and ring_version>=268) or (size==BULK_SIZE and (completed_buffer or ring_version>=281))
            or (size==STOPPED_PAIR_SIZE and completed_buffer) or (size==LARGE_SIZE and ring_version>=285) or (size==EIGHT_SIZE and ring_version>=287),tag+" waveform size")
    require(w[0]==4095 and w[1]==expected and w[2] in (0,4096)
            and w[3:6]==(4096,4096,w[2]) and d[9]==(79 if w[2] else 81),tag+' route/offset')
    require(w[6] in (0,512) and (w[7]==512 or w[6]==w[7]==0) and w[8:10]==(w[6],0)
            and 1<=w[10]<=512 and w[11]&~0x40000==0x401 and 1<=polls<=256
            and w[12]>>16 in (0x13,0x93,0xd3) and w[13] in (0x13,0x93,0xd3)
            and w[14:16]==(0,size) and all(x&0x470f==0x101 for x in w[16:18])
            and sum(w[18:20])<=size and w[20:22]==(0,size) and 1<=w[22]<=1024 and w[23]==size//8
            and w[24]&~0x40000==0x402 and 1<=w[25]<=512 and w[26]==w[27]==0x9999c010
            and w[28] in (0x13,0xd3) and w[29]&0x0c008fff==1 and w[30:]==(size,8388608 if size in (EIGHT_SIZE,STOPPED_PAIR_SIZE) else 2097152 if size==LARGE_SIZE else 524288 if size==BULK_SIZE else 65536),
            tag+' credits/seek')
    return polls if deferred else None


def match_front(config,row):
    if 'rangesMV' in config:
        if __package__:
            from .verify_analog import unpack_sweep
        else:
            from verify_analog import unpack_sweep
        version=row.get('ProbeVersion',0)
        require(version>=150 and 'AnalogRangeMV' not in row and 'AnalogBandwidthMHz' not in row and
                'AnalogSweep' in row,'ambiguous mixed stream')
        paths=unpack_sweep(row['AnalogSweep'],version)
        require(paths[0]!=paths[1] and list(zip(config['rangesMV'],config['bandsMHz']))==list(paths),
                'mismatched sweep')
        for i,(mv,band) in enumerate(paths):
            require(row.get(f'AnalogRange{i}MV')==mv and row.get(f'AnalogBandwidth{i}MHz')==band,
                    'changed stream input')
    else:
        require(not any(k in row for k in ('AnalogSweep','AnalogRange0MV','AnalogRange1MV',
                                           'AnalogBandwidth0MHz','AnalogBandwidth1MHz')),
                'unexpected mixed preset')
        check(config,'front-end selection',rangeMV=row['AnalogRangeMV'],filterMHz=row['AnalogBandwidthMHz'])


def arm_window(a):
    require(type(a) is dict and set(a)=={'beginUS','endUS'} and
            all(type(x) is int for x in a.values()),'invalid arm fields')
    begin_arm,end_arm=a['beginUS'],a['endUS']
    require(0<begin_arm<=end_arm<(1<<64)-10*DEADLINE and end_arm-begin_arm<8000,
            'arm interval')
    return begin_arm,end_arm


STEP_NAMES = [str(i) for i in range(9)] + (
    'Tag DAC From Before Active After Checks Modes Inputs Other Selected Elapsed').split()


WAIT_NAMES='Tag DAC Center Before Active After Checks Modes Fill Inputs Elapsed'.split()


def wait_names(f):
    value=f.get('RingFrontEdgeChecks')
    require(type(value) is int and 0<=value<2**63 and value>>32==127 and
            3<=(value&0xffffffff)<=31,'edge observation count')
    return list(map(str,range(value&0xffffffff)))+WAIT_NAMES


def wait_selector(tag,field,inputs,version):
    """Map the wire value back to NI's signed setpoint and rearm request."""
    if tag>>28 in (4,7):
        require(version>=210,'unsupported wait clock')
        tag^=1<<28
    if tag>>28==6:
        require(version>=209 and ((tag>>12)&65535)==field,'wrong fine wait preset')
        if __package__:
            from .verify_sense import relative_selector
        else:
            from verify_sense import relative_selector
        return relative_selector(tag,inputs,single=True)
    else:
        key=tag&511
        slot=key-1 if key<=32 else key-256
        channel,rising=slot&1,slot&2==0
        span=inputs[channel][0]
        step=(40+slot//8*(20 if key<=32 else 2))*(-1 if slot&4 else 1)
        marker=(0x5160b600 if field==1000 else (0x5a000000|field<<9)) | key
        require(1<=key<=32 or (264<=key<=495 and (slot//8)%10),'invalid input key')
        require(tag==marker and span*step%400==0,'wrong input tag or fractional legacy level')
        percent=0
    uv=span*step*5//2
    return key,channel,rising,uv,percent


def local_start_receiver(before,active,after,version):
    if __package__:
        from .verify_analog import SUPPORTED_PRESET_VERSION
    else:
        from verify_analog import SUPPORTED_PRESET_VERSION
    if version>=238:
        code,initial=divmod(before[0],65536)
        valid={0x51b1:(0,),0x51b2:(2,),0x51b3:(0,2,0x4000),0x51b4:(2,)}
        if initial not in valid.get(code,()):
            return False
        before=(initial,before[1])
    if before[0] not in (0,2,0x4000) or (before[1],active[1],after[1])!=(0x10df,0x11df,0x10df):
        return False
    if active[0]==0x47:
        return 230<=version<=SUPPORTED_PRESET_VERSION and before[0]==2 and after[0] in (0x3c076,0x3c077)
    idle=(before[0],0x3c076,0x3c077)
    return ((active[0] in (*idle,0x46,0x10148) or (before[0],active[0])==(2,3)) and after[0] in (*idle,0x4000))


def input_start(report,table=None):
    """The inactive input stays at its calibrated center throughout the wait."""
    f=report['front']['fields']
    v={k:f.get('RingFrontEdge'+k) for k in wait_names(f)}
    require(all(type(x) is int and 0<=x<2**63 for x in v.values()) and
            not any(k.startswith('RingFrontStep') for k in f),'invalid edge evidence')
    def pair(k,bits=32):
        b,a=divmod(v[k],1<<bits)
        return a,b
    tag=v['Tag']
    if __package__:
        from .verify_analog import unpack_sweep
    else:
        from verify_analog import unpack_sweep
    field=f.get('RingFrontKey')
    require(type(field) is int and 0<field<=65535 and (field==1000 or report['probeVersion']>=208),
            'edge preset outside this version')
    inputs=unpack_sweep(field,report['probeVersion'])
    key,channel,rising,uv,percent=wait_selector(tag,field,inputs,report['probeVersion'])
    span=inputs[channel][0]
    mv=uv//1000 if uv%1000==0 else uv/1000
    s=pairs(report['summary'])
    seconds=20 if tag>>28 in (4,7) else 40
    require(report['probeVersion']>=207 and report['seconds']==seconds and
            'pairedArm' not in report and 'sharedStart' not in report and
            s[10]==(0x400,0) and s[11][0]==1042 and s[3]==(PERIOD_NS[seconds]*5//4,1),'wrong input trigger')
    low,high=pair('DAC',16)
    center=pair('Center',16)
    require(low!=high and all(1024<=x<=3072 for x in (low,high)) and
            center==(f.get('RingFrontOffset0'),f.get('RingFrontOffset1')),'wrong threshold or offset')
    if table is not None:
        if __package__:
            from .verify_sense import settings
        else:
            from verify_sense import settings
        other=inputs[1] if inputs[1]!=inputs[0] else None
        plan=settings(table,inputs[0][0],key,inputs[0][1],version=report['probeVersion'],
                      other=other,receive=True)[0]
        check(plan,'edge DAC and center',rangeMV=span,input=channel,rising=rising,levelMV=mv,
              offsetDAC=list(center),lowDAC=low,highDAC=high)
    before,active,after=(pair(k) for k in ('Before','Active','After'))
    require(local_start_receiver(before,active,after,report['probeVersion']),
            'edge isolation or clock')
    n=pair('Checks')[0]
    mask=(1<<n)-1
    waiting,moving=pair('Modes')
    fill=v['Fill']
    quiet=waiting==(1<<21)-1
    staged,elapsed=pair('Elapsed')
    t,raw=zip(*(pair(str(i)) for i in range(n)))
    require(waiting<1<<21 and not waiting&(waiting+1) and pair('Inputs')==(mask,mask) and
            waiting|moving|fill==mask and not (waiting&moving or waiting&fill or fill&moving) and
            1000<=staged<30000 and 0<t[0]<=t[-1]<=elapsed<120000 and
            all(y>=x+2000 for x,y in zip(t,t[1:])) and all(x<=y for x,y in zip(raw,raw[1:])) and
            all(x<64+SIZE+GUARD and x%8==0 and (x==0 or not waiting&(1<<j)) for j,x in enumerate(raw)),
            'edge wait ordering or alignment')
    if quiet:
        require(n==21 and elapsed>=40000 and s[0]==(0,0) and not any(raw),
                'unclean empty wait')
    else:
        require(moving==7<<(n-3) and s[9][0]==1 and s[0][0]>0 and s[6][0]>=elapsed and
                64<=raw[-3]<raw[-2]<raw[-1]<=s[7][0]<64+SIZE+GUARD and
                s[8][1]==s[15][1]==0xc03,'insufficient edge progress')
    delay=elapsed if quiet else t[-3]
    require(pairs(report['trace'])[11:14]==[(tag,delay),(v['DAC'],v['Center']),(t[-1],raw[-1])],
            'changed edge evidence')
    result=dict(source='analogInputEdge',tag=tag,channel=channel,rising=rising,levelMV=mv,
                rangeMV=span,bandwidthMHz=inputs[channel][1],
                thresholdDAC=[low,high],centerDAC=list(center),observationUS=list(t),cursorBytes=list(raw),
                stagedUS=staged,elapsedUS=elapsed,expired=quiet,settlingGroups=0,voltageVerified=False)
    if report['probeVersion']>=209:
        result.update(levelUV=uv,hysteresisPercent=percent or None)
    return result


def inspect_no_start(path,fixture=False,*,table=None,paired=False):
    """Read the zero-cursor completion. It is never a .pxstream file."""
    require(path.is_file() and not path.is_symlink() and 0<path.stat().st_size<=65536,
            'missing, linked or excessive wait report')
    with path.open('rb') as f:
        data=f.read(65537)
    r=json.loads(data)
    required=('calibrated card control front origin probeVersion referenceSource registryID seconds '
              'sha256 stats summary synchronized timebaseVerified trace').split()
    if paired:
        required.extend(['pairedArm', 'sharedStart'])
    require(type(r) is dict and set(r)==set(required) and len(data)<=65536 and
            data==json.dumps(r,sort_keys=True,separators=(',',':'),allow_nan=False).encode(),
            'noncanonical edge report')
    rid=r['registryID']
    require(type(r['probeVersion']) is int and 207<=r['probeVersion']<=304 and r['card'] in ('A','B') and
            type(rid) is str and len(rid)<=18 and 0<int(rid,16)<1<<64 and hex(int(rid,16))==rid,
            'edge report identity')
    zeros=('firstEndUS firstProgress firstReceiveUS frames lastAcknowledgement lastEndUS lastProgress '
           'lastPublished lastReceiveUS matches maxBatch maxMasterUS peakOutstanding retainedBytes totalMasterUS').split()
    stats=dict.fromkeys(zeros,0)
    stats['minMargin']=(1<<63)-1
    seconds=r.get('seconds')
    require(type(seconds) is int and ((not paired and seconds==40) or
            (seconds==20 and r['probeVersion']>=210) or
            (paired and seconds in (150,900) and r['probeVersion']>=214)),
            'unsupported wait duration')
    div=PERIOD_NS[seconds]*5//4
    deadline=flow_limits(seconds)[2]
    check(r,'wait header',origin='fixture' if fixture else 'directDMA',seconds=seconds,referenceSource='PXI_Clk10',
          calibrated=False,synchronized=False,timebaseVerified=False,sha256=sha256(b'').hexdigest())
    require(same(stats,r['stats']),'data counters on empty wait')
    require(all(type(r[k]) is list for k in ('summary','trace','control')) and
            type(r['front']) is dict,'bad wait control')
    s,t,c=map(pairs,(r['summary'],r['trace'],r['control']))
    fields=r['front'].get('fields')
    require(type(fields) is dict and type(fields.get('RingFrontKey')) is int,'invalid wait front')
    held=(fields['RingFrontKey'] & 0xffff0000) if paired else 0
    require(s==[(0,0),(0,1),(0,0),(div,1),(STEP,OVERLAP),(SPAN,deadline),
                (0,0),(0,0),(0,0),(0,0),(0x400|held,0),(LIMITS[seconds],0),(0,0),(0,0),(0,0),(0,0)],
            'nonzero wait cursor or DMA')
    cfg=front_fields(r,0,table=table)
    start=cfg.get('sharedEdge' if paired else 'start',{})
    require(start.get('expired') is True and
            cfg['setupUS']+cfg['releaseUS']+start['stagedUS']+start['elapsedUS']<=r['control'][3]<500000,
            'empty wait timing')
    idle,serial=t[4]
    config,status=t[5]
    require(t[0] in ((0,0),(4,4)) and t[1] in ((0,16),(2,16)) and t[2][0]==t[1][0] and
            t[2][1] in (0x13,0xd3) and t[3]==(0x8e0,0x80000440) and
            3<=idle<=384 and 4<=serial<=512 and 4<=config<=512 and status&3==2 and
            t[6:11]==[(2048,SPAN),(div,STEP),(0xf004,0),(1,0),(0x102,0)] and
            t[14:]==[(0,0)]*2 and all(x&~0x40000==0x402 for x in c[15]),'wait route or cleanup')
    reads,writes=93+idle+serial+config+int(not paired and r['probeVersion']>=238),50+2*idle
    if paired:
        require(t[11:14]==[(0,0)]*3 and div==6250,'unexpected edge injection during passive wait')
        reads+=(67+6*start['checks'] if r['card']=='A' else 63)+3
        writes+=(25+3*start['checks'] if r['card']=='A' else 19)+6
    require(c==[(0,10),(0x7c7f,1),(reads,writes),c[3],(0,0),(1,2),(2,1),(1,4),
                (0,0),(0,0),(0,0),(0,0),(0xc03^(held>>26),div),(0xd3,0),(65535,65535),c[15]],
            'empty wait controller')
    delta=dict(RingLimit=LIMITS[seconds],RingNoStart=1,RingEarly=0,RingRound=1,RingClosed=1,RingSource=4,
               RingPrevious=0,RingHighWater=0,RingAck=0,StreamReady=0,StreamFailure=0,StreamPrior=0,
               StreamDivisor=div,StreamStable=0,StreamEntered=0,StreamCompleted=0,StreamMatches=0,
               StreamIdle=1,StreamBias=0,StreamFlags=0x7c7f,StreamReads=reads,StreamWrites=writes,
               StreamStopped=65535,StreamRetained=0,StreamRestored=1,**r['front']['fields'])
    if paired:
        delta.update(RingDuo=1,RingTickets=1,RingStart=start['tag'],RingStartReady=1,
                     RingStartClosed=1,RingStartPolls=3,RingStartPins=127,RingStartPulse=0)
    details=dict(front=cfg,noStart=True,frames=0,groups=0,round=1,divisor=div,waveformDMA=False,
                 stable=0,previousStop=0,finiteSource=4,stoppedEarly=False,reportSHA256=sha256(data).hexdigest())
    return r,delta,details


def step_start(report, table=None):
    """Decode the sealed disconnected comparator stimulus, including table identity."""
    f = report.get('front', {}).get('fields', {})
    if 'RingFrontEdgeTag' in f:
        return input_start(report,table)
    if 'RingFrontStepTag' not in f:
        return None
    if __package__:
        from .verify_analog import coefficients
    else:
        from verify_analog import coefficients
    v = {k:f.get('RingFrontStep'+k) for k in STEP_NAMES}
    require(all(type(x) is int and 0 <= x < 2**63 for x in v.values()), 'invalid step word')
    def pair(k,bits=32):
        b,a = divmod(v[k],1<<bits)
        return a,b
    tag = v['Tag']
    key = tag & 255
    channel = (key-1)&1
    rising = key<=2
    mv = -40 if rising else 40
    s = pairs(report['summary'])
    require(report['probeVersion']>=206 and report['seconds']==40 and
            'sharedStart' not in report and 'pairedArm' not in report and
            key in (1,2,67,68) and tag==(0x5160b500|key) and f.get('RingFrontKey')==1000 and
            s[9][0]==1 and s[10]==(0x400,0) and s[11][0]==1042 and s[3]==(12500,1),
            'not a new, independent step acquisition')
    low,high = pair('DAC',16)
    initial = pair('From',16)
    require(low!=high and all(1024<=x<=3072 for x in (low,high)),'step DAC range')
    for i in (0,1):
        center = f['RingFrontOffset'+str(i)]
        require(8192<=initial[i]<=57344 and 500<=(center-initial[i] if rising else initial[i]-center)<=12000,
                'offset on wrong side')
        if table is not None:
            bias,levels = coefficients(table,i,rising,level_mv=mv if i==channel else 0,
                                        version=report['probeVersion'],band=20)
            require(bias[0]==center and initial[i]==bias[2 if rising else 1] and
                    (i!=channel or tuple(levels)==(low,high)), 'comparator table mismatch')
    before,active,after = (pair(k) for k in ('Before','Active','After'))
    require(local_start_receiver(before,active,after,report['probeVersion']) and
            pair('Checks')==(9,127) and pair('Modes')==(63,448) and pair('Inputs')==(511,511),
            'step isolation, receiver or clock')
    t,raw = zip(*(pair(str(i)) for i in range(9)))
    staged,elapsed = pair('Elapsed')
    require(61000<=staged<100000 and t[8]<=elapsed<120000 and elapsed<=s[6][0] and
            all(y>=x+2000 for x,y in zip(t,t[1:])) and not any(raw[:6]) and
            64<=raw[6]<raw[7]<raw[8]<=s[7][0]<64+SIZE+GUARD and all(x%8==0 for x in raw)
            and s[8][1]==s[15][1]==0xc03, 'step time or cursor')
    for j,k in enumerate(('Other','Selected')):
        a,b=pair(k)
        require(t[2+3*j]<=a<=b-30000<=t[3+3*j]-30000, 'step order')
    require(pairs(report['trace'])[11:14]==[(tag,t[6]),(v['DAC'],v['From']),(t[8],raw[8])],
            'comparator history')
    return dict(source='internalAnalogStep',tag=tag,channel=channel,rising=rising,levelMV=mv,
                thresholdDAC=[low,high],preBiasDAC=list(initial),observationUS=list(t),cursorBytes=list(raw),
                stagedUS=staged,settlingGroups=min(s[0][0]*3840,(s[7][0]+7)//8),voltageVerified=False)


def probe_fields(report):
    """Reconstruct the bounded output receipt, independent of the Swift reader."""
    front=report['front']
    pulse=front['pfi1']
    current=report['probeVersion']>=292
    keys={'round','echo','startUS','stopUS','checks'} | ({'probeX'} if current else set())
    require(type(pulse) is dict and set(pulse)==keys
            and all(type(x) is int for x in pulse.values()), 'bad PFI 1 receipt')
    a,b,k=pulse['startUS'],pulse['stopUS'],pulse['checks']
    s=pairs(report['summary'])
    require(report['probeVersion']>=291 and report['seconds']==1 and s[3]==(500,1)
            and s[11]==(652,0) and s[0]==(652,652) and s[8][1]==s[15][1]==0xc03
            and s[10][0]==1023+pulse['round'] and 1<=pulse['round']<=16
            and not {'pairedArm','sharedStart','stimulus'} & report.keys()
            and (front['fields']['RingFrontKey'],pulse.get('probeX',1)) in ((10000,1),(1000,10),(33768,10))
            and not any(x in front['fields'] for x in ('RingFrontStepTag','RingFrontEdgeTag','RingFrontGate'))
            and 98000<=a<(240000 if current else 140000) and 64000<=b-a<100000 and 5<=k<=36
            and pulse['echo'] in (0,0x130), 'unsafe or incomplete PFI 1 burst')
    return dict(PFI1Round=pulse['round'],PFI1Stage=6,PFI1Ready=1,PFI1Routed=1,PFI1Echo=pulse['echo'],
                PFI1Started=1,PFI1Stopped=1,PFI1Released=1,PFI1Restored=1,PFI1StartUS=a,PFI1StopUS=b,
                PFI1Checks=k,PFI1Reads=4*k+4,PFI1Writes=5,**({'PFI1ProbeX':pulse['probeX']} if current else {}))


def front_fields(report,final,*,table=None):
    if 'pairedArm' in report:
        arm_window(report['pairedArm'])
    f=report['front']
    require(type(f) is dict and set(f)-{'pfi1'}=={'binding','tableSHA256','fields'} and
            type(f['binding']) is int and 0<f['binding']<1<<64 and
            type(f['tableSHA256']) is str and len(f['tableSHA256'])==64 and
            set(f['tableSHA256'])<=set('0123456789abcdef'),'bad stream calibration identity')
    p=f['fields']
    names=('Key Offset0 Offset1 Cap0 Cap1 Commands Writes AtArm ReadyPolls WaitUS SetupUS '
           'ReleaseUS IdleChecks Returned Phase Failure Ready').split()
    if report['probeVersion']>=174 and type(p) is dict and type(p.get("RingFrontKey")) is int and p["RingFrontKey"]>>26:
        names.append("Termination")
    shared=type(p) is dict and 'RingFrontGate' in p
    if shared:
        require('pairedArm' in report and 'sharedStart' in report and 'RingFrontStepTag' not in p and
                'RingFrontEdgeTag' not in p,'invalid comparator combination')
        names+=['Gate','Level']
    passive=type(p) is dict and 'RingFrontEdgeTag' in p
    triggered=type(p) is dict and 'RingFrontStepTag' in p
    if passive:
        names+=['Edge'+k for k in wait_names(p)]
    elif triggered:
        names+=['Step'+k for k in STEP_NAMES]
    require(type(p) is dict and set(p)=={'RingFront'+k for k in names}
            and all(type(x) is int for x in p.values()),'bad front counters')
    v={k:p['RingFront'+k] for k in names}
    tag,preset=divmod(v['Key'],65536)
    path,index=divmod(tag,256)
    term,mask=divmod(path,4)
    if report['probeVersion']>=174 and term:
        require(v['Termination']==(0x0c030c03^term),'missing or mismatched impedance status')
    require(type(report['probeVersion']) is int and 118<=report['probeVersion'] and
            ((report['summary'][10]>>16)&0xffff)==tag and
            (not tag or report['probeVersion']>=(146 if 'pairedArm' in report else 125)) and
            (not term or 1<=term<=3 and report['probeVersion']>=141) and
            (not mask or 1<=mask<=3 and report['probeVersion']>=138) and
            (not index or 128<=index<=208 and index!=168),'invalid held offset or coupling request')
    a,b=divmod(index-128,9) if index else (4,4)
    positions=[a-4,b-4]
    if __package__:
        from .verify_analog import unpack_sweep, transition_us
        from .verify_manual import held_latch, held_row
    else:
        from verify_analog import unpack_sweep, transition_us
        from verify_manual import held_latch, held_row
    inputs=unpack_sweep(preset,report['probeVersion'])
    mixed=inputs[0]!=inputs[1]
    require(not mixed or report['probeVersion']>=150,'unsupported mixed stream')
    mv,band=inputs[0]
    for i,(span,_) in enumerate(inputs):
        require(not term&(1<<i) or span<5000 or (span==5000 and not positions[i]),
                'stream impedance or offset')
    loads=(term&1)+(term>>1)
    latch=held_latch(mv,mask,term,other=inputs[1][0])
    offsets,caps=[v['Offset0'],v['Offset1']],[v['Cap0'],v['Cap1']]
    if table is not None:
        if __package__:
            from .verify_manual import centers
            from .calibration_map import LOGICAL_BYTES
        else:
            from verify_manual import centers
            from calibration_map import LOGICAL_BYTES
        require(type(table) is bytes and len(table)==LOGICAL_BYTES and
                sha256(table).hexdigest()==f['tableSHA256'],'wrong calibration size or digest')
        actual,expected,n,total=centers(table,mv,band,positions,mask=mask,term=term,other=inputs[1])
        require(actual==offsets and expected==caps,
                'calibration, center or capacitor mismatch')
    count=12+4*loads
    setup,release=20500+1000*loads,10000+1000*loads
    for i,(a,b,step) in enumerate(zip(offsets,caps,positions)):
        require((8192<=a<=57344 if step else 24576<=a<=40960) and 0<=b<=65535,'offset or capacitor')
        count+=2*((a!=32768)+(b!=0))
        dac=30000*(a!=32768)+10000*(b!=0)
        wait=2650+dac if term&(1<<i) else transition_us(inputs[i][0],dac)
        setup+=wait
        release+=wait-(600 if term and mask&(1<<i) else 0)
    if table is not None:
        require(n==count and total==setup+release,'stream control budget')
    step=step_start(report,table) if triggered or passive else None
    analog=shared and report['card']=='A'
    stepped=analog and (v['Gate'] & ~255)==0x5160bc00
    passive=passive or (analog and not stepped)
    triggered=triggered or stepped
    n=count+21*triggered+9*passive
    polls=97+6*len(step['observationUS']) if step else 60
    check(v,'stream analog controls',Commands=n,AtArm=(latch<<16)+count+4+loads,
          Writes=2*count+4+2*loads+50*triggered+22*passive,WaitUS=setup+release+122000*triggered+2000*passive,
          IdleChecks=3,Returned=1,Phase=5,Failure=0,Ready=1)
    require(2*n<=v['ReadyPolls']<=(min(256*n,3072-polls) if report['probeVersion']>=128 else 256) and setup+1000*analog<=v['SetupUS']<160000
            and release+1000*bool(step or analog)<=v['ReleaseUS']<150000 and
            v['SetupUS']+v['ReleaseUS']+final+(step['stagedUS'] if step else 0)<=report['control'][3],'front-end time')
    result=dict(rangeMV=mv,filterMHz=band,offsets=offsets,capacitors=caps,
                tableSHA256=f['tableSHA256'],settingsWrites=v['Writes'],
                setupUS=v['SetupUS'],releaseUS=v['ReleaseUS'],restored=True)
    if 'pfi1' in f:
        probe_fields(report)
        result['pfi1']=f['pfi1']
    if shared:
        if __package__:
            from .verify_launch import gated
        else:
            from verify_launch import gated
        result['sharedEdge']=gated(report,expired=report['stats']['frames']==0,table=table)
    if step:
        result['start']=step
    if mixed:
        result.update(rangesMV=[x for x,_ in inputs],bandsMHz=[x for _,x in inputs])
    if term or mixed:
        rows=[held_row(i,*inputs[i],mask,term) for i in (0,1)]
        result.update(bandwidthMHz=[row[2] for row in rows])
        if term:
            result.update(impedanceOhms=[row[0] for row in rows])
    if mask:
        result.update(coupling=['AC' if mask&(1<<i) else 'DC' for i in (0,1)])
    if tag:
        result.update(positionSteps=positions,requestedOffsetMV=[j*inputs[i][0]/32 for i,j in enumerate(positions)])
    return result


def start_evidence(report):
    if 'sharedStart' not in report:
        return (0,0,0)
    if __package__:
        from .verify_launch import start
    else:
        from verify_launch import start
    require(report['probeVersion']>=204 and report['seconds'] in (20,150,900) and 'pairedArm' in report and
            type(report['sharedStart']) is dict and set(report['sharedStart'])=={'words'},
            'start option requires a D6250 pair')
    card=report['card']
    v=report['sharedStart']['words']
    if 'RingFrontGate' in report.get('front',{}).get('fields',{}):
        if __package__:
            from .verify_launch import gated
        else:
            from verify_launch import gated
        proof=gated(report)
        s=pairs(report['summary'])
        require(proof['lastAckUS']-v[12]<=s[6][0] and v[31]-v[12]>=s[13][1] and
                proof['elapsedUS']<=report['control'][3] and proof['progressBytes'][-1]<=s[7][0] and
                s[9][0]==1 and s[8][1]==s[15][1]==(0xc03^(report['front']['fields']['RingFrontKey']>>26)),
                'passive START and stream progress disagree')
        return proof['tag'],proof['polls'],proof['observationUS'][0]
    evidence=start(v,card,report['registryID'],report['probeVersion'],report['seconds'],stream=True)
    require(tuple(v[12:14])==tuple(arm_window(report['pairedArm'])),'other arm interval')
    delay=v[7 if card=='A' else 5]-v[12]
    fresh,tail=pairs(report['summary'])[6],pairs(report['summary'])[13]
    require(0<=delay<20000 and 0<=v[11 if card=='A' else 7]-v[12]<=fresh[0] and
            v[31]-v[12]>=tail[1] and v[31]-v[30]<=report['control'][3] and
            evidence['progressBytes'][-1]<=pairs(report['summary'])[7][0] and
            pairs(report['summary'])[9][0]==1,'stream cursor and start disagree')
    return v[0]>>32,v[27]>>32,delay


def control(report,n,first,last,stats):
    s,v,t=map(pairs,(report['summary'],report['control'],report['trace']))
    wide=s[11][0]==DOUBLE_LIMIT
    bulk=BULK_PERIOD.get(s[11][0])
    limit=s[11][0] if bulk else DOUBLE_LIMIT if wide else LIMITS[report['seconds']]
    stride=bulk_size(limit)-OVERLAP if bulk else 2*STEP if wide else STEP
    div=(bulk or PERIOD_NS[report['seconds']])*5//4
    minimum,ceiling,deadline=flow_limits(report['seconds'])
    fast_turn=limit in TURN_PERIOD
    if fast_turn:
        deadline=turn_deadline(limit)
        ceiling=8000*deadline//bulk
    elif bulk:
        deadline=DEADLINE*bulk//1000
    flow=minimum>0
    extended=minimum==186
    start=point([x for k in s[6:9] for x in k],deadline)
    final=point([x for k in s[13:] for x in k],deadline,ceiling)
    stable=s[2][0]
    encoded,previous=s[10]
    tag,sequence=divmod(encoded,65536)
    source,prior=divmod(sequence,256)
    timing=report['seconds'] in CLOCK_LIMITS.values()
    if timing:
        require(report['probeVersion']>=(191 if report['seconds']==5 else 198) and
                source==4 and 'pairedArm' not in report and
                tag==check_clock_point(report['seconds'],prior+1) and
                report.get('front',{}).get('fields',{}).get('RingFrontKey')==10000+(tag<<16),
                'two-input timing source, round or preset')
    # An ordinary front-end round may share a duration with a wait,
    # or a divider with a sweep or dual-card capture. Only this one
    # source has paired clock programming outside the sweep.
    single=(report['probeVersion']>=228 and source==4 and not flow and
            'pairedArm' not in report and 'sharedStart' not in report and
            not {'RingFrontStepTag','RingFrontEdgeTag','RingFrontGate'}.intersection(
                report.get('front',{}).get('fields',{})))
    if bulk:
        require(report['seconds']==bulk_seconds(limit) and report['probeVersion']>=bulk_version(limit) and single and
                tag==0 and report['front']['fields']['RingFrontKey']==1000 and
                1<=n<=limit and 1<=stats['peakOutstanding']<=4,'bulk selection')
    if wide:
        require(report['seconds']==1 and report['probeVersion']>=268 and single and
                prior==tag==previous==0 and report['front']['fields']['RingFrontKey']==1000 and
                1<=stats['peakOutstanding']<=32,'wide selection')
    clock_pair=timing or (single and (fast_turn or report['seconds'] in (1,2,12,8,60,16,120,40,300)))
    ratio=(0x02000000|div) if clock_pair else div
    words=[(31,ratio),(0xe801e848,0x6801e848),(0x32000000|div,0x0a000000|div)] if clock_pair else [(0,0)]*3
    if fast_turn:
        require(stable-physical_start(n-1,True,stride)<SPAN-GUARD,
                'overwritten bulk final window')
    if flow:
        last_start=physical_start(n-1,True)
        require(source in (0,4) and not prior and not previous and
                t[15]==(0,0) and stable-last_start<SPAN-GUARD,'circular entry or final overwrite')
    require(not tag or source==4,'unexpected position in stream sequence')
    require(source in range(5) and (not source or report['probeVersion']>=87)
            and ('front' in report)==(source==4),'finite source')
    if source==4:
        require(118<=report['probeVersion']<=304 and ('pairedArm' not in report or report['probeVersion']>=121) and t[15]==(0,0),
                'fixed-front stream version or record count')
        front=front_fields(report,final[1])
        if 'start' in front:
            # The independent comparator decoder checked all three words.
            words=t[11:14]
        if report['probeVersion']>=174 and tag>>10:
            require(start[3]==final[3]==(0xc03^(tag>>10)),'front-end status at first or final sample')
    baseline=t[15]==(0,0) or (source and not prior and t[15]==(2,0))
    require(baseline,'unexpected completed records before stream')
    repeat=report['probeVersion']>=84
    if repeat:
        small=(bulk_size(limit) if bulk else SIZE)+GUARD+64<=previous<SPAN and previous%64==0
        prior_limit=completed_turn(previous)
        complete=fast_turn and prior_limit is not None and report['probeVersion']>=bulk_version(prior_limit)
        require(prior<16 and (previous==0 if not prior else small or complete) and stable%64==0,
                'preceding round/position')
    else:
        require(prior==previous==0,'unexpected prior')
    # A and B both wait for the 30 ms settle on A. The first transfer
    # still starts at zero. Only this isolated pair may be one window ahead.
    stepped=source==4 and front.get('sharedEdge',{}).get('comparatorKey',0) in (8193,8194,8259,8260)
    require(s[:2]==[(n,n),(stats["matches"],1)] and stable==s[2][1] and final[2]<=stable<ceiling
            and s[3:6]==[(div,1),(stride,OVERLAP),(SPAN,deadline)] and s[10:13]==[
                (encoded,previous),(limit,int(n<limit)),(stats['peakOutstanding'],stats['lastAcknowledgement'])]
            and start[1]<=first[0] and start[2]<(bulk_size(limit) if bulk else SIZE)+GUARD+64+int(stepped)*STEP and start[2]<first[2]
            and last[2]<final[2] and stats['lastEndUS']<=final[0], 'controller summary')
    startup,cursors=s[9]
    polls,seen=v[7]
    idle,serial=t[4]
    config,mask=t[5]
    reads,writes=v[2]
    role,active,_=start_evidence(report)
    a=role==0x5160b440
    local_reads=int(report['probeVersion']>=238 and source==4 and 'start' in front)
    extra_reads=((64 if a else 57)+active+int(report['probeVersion']>=236)
                 +int(report['probeVersion']>=278)) if role else local_reads
    extra_writes=(25 if a else 16)+2*active if role else 0
    if role and role not in (0x5160b440,0x5160b441):
        a=report['card']=='A'
        checks=(report['sharedStart']['words'][28]>>16)&65535
        extra_reads=(67+checks+5*(checks-1) if a else 63)+active
        extra_writes=(25+3*checks-1 if a else 19)+2*active
    require(1<=startup<=128 and cursors==n+1 and polls==startup+cursors
            and 3<=idle<=384 and serial>=4 and config>=4 and mask&3==2 and
            reads==92+extra_reads+5*(n+1)+polls+idle+serial+config<=(300000 if extended else 75000 if flow else 50000) and
            writes==49+n+extra_writes+2*(polls+idle)+2*clock_pair<=(150000 if extended else 37500 if flow else 25000),'controller polling and register accounting')
    total_limit=deadline+150000
    if limit==91 and report['probeVersion']>=290:
        setup=report['front']['fields']['RingFrontSetupUS']
        require(type(setup) is int and 0<setup<160000, 'unverified D15 setup interval')
        total_limit+=setup
    require(v[:2]==[(0,10),(0x7c7f,1)] and v[3][1]==0 and final[1]<=v[3][0]<total_limit
            and v[4]==(0,0) and v[5][0]==1 and v[5][1] in (3,5) and v[6]==(5,1) and seen in (32,40)
            and v[8:15]==[(first[2],0),(0,0),(final[2],0),(0,0),(final[3],ratio),(0xd3,0),(65535,65535)]
            and all(x&~0x40000==0x402 for x in v[15]),'controller shutdown')
    require(t[0][0]==t[0][1] in (0,4) and t[1][0]==t[2][0] in (0,2) and t[1][1]==16
            and t[2][1] in (0x13,0xd3) and t[3]==(0x8e0,0x80000440)
            and t[6:9]==[(2048,SPAN),(div,stride),(0xf004,0)]
            and t[9:11]==([(1,0),(0x105,0)] if startup==1 else [(2,0),(0x103,startup*256+5)])
            and t[11:14]==words and t[14] in ((0,0),(previous,0)),'controller history')
    fields=dict(StreamReady=1,StreamPrior=(0,1,2,1,0)[source],StreamFailure=0,StreamFlags=0x7c7f,StreamEntered=n,
                StreamCompleted=n,StreamMatches=stats["matches"],StreamDivisor=div,StreamIdle=1,StreamBias=0,
                StreamStable=stable,StreamStopped=65535,StreamRetained=0,StreamRestored=1,
                StreamReads=reads,StreamWrites=writes,RingLimit=limit,RingEarly=int(n<limit),
                RingHighWater=stats['peakOutstanding'],RingAck=stats['lastAcknowledgement'])
    if wide or bulk:
        fields['RingWindowBytes']=stride+OVERLAP
    if timing or single:
        fields.update(StreamClockSteps=31 if clock_pair else 0,StreamClockRatio=ratio)
    if repeat:
        fields.update(RingPrevious=previous,RingRound=prior+1,RingClosed=prior+1)
    if report['probeVersion']>=87:
        fields.update(RingSource=source)
    if source==4:
        fields.update(report['front']['fields'])
        if 'pfi1' in report['front']:
            fields.update(probe_fields(report))
    return fields


def inspect(path,fixture=False,*,paired=False,turns=None,retained_block=None,final_samples=None,observe_frame=None):
    digest,retained,entire=sha256(),sha256(),sha256()
    with Path(path).open('rb') as f:
        header=f.read(HEADER)
        length=int.from_bytes(header[8:16],'little')
        wide=header[:8]==b'SD200R02'
        eight=header[:8]==b'SD200R06'
        large=eight or header[:8]==b'SD200R05'
        fast_turn=large or header[:8]==b'SD200R04'
        bulk=fast_turn or header[:8]==b'SD200R03'
        units=256 if eight else 64 if large else 16 if bulk else 2 if wide else 1
        stride=STEP*units
        size=stride+OVERLAP
        frame_length=size+320+16
        slots=4 if large else 64//units
        require(len(header)==HEADER and (wide or bulk or header[:8]==b'SD200R01') and 0<length<=HEADER-48,'file header')
        data=header[48:48+length]
        require(not any(header[48+length:]) and sha256(data).digest()==header[16:48],'header checksum')
        entire.update(header)
        r=json.loads(data)
        check(r,'header',origin='fixture' if fixture else 'directDMA',referenceSource='PXI_Clk10',
              calibrated=False,synchronized=False,timebaseVerified=False)
        require(type(r['probeVersion']) is int and 83<=r['probeVersion']<=9999 and r['card'] in ('A','B')
                and 0<int(r['registryID'],16)<1<<64 and hex(int(r['registryID'],16))==r['registryID'],
                'identity')
        require(type(r['seconds']) is int and r['seconds'] in LIMITS and
                (r['probeVersion']>=86 or PERIOD_NS[r['seconds']]==1000) and
                (r['probeVersion']>=137 or PERIOD_NS[r['seconds']]!=400) and
                (r['probeVersion']>=183 or PERIOD_NS[r['seconds']]!=600) and
                (r['probeVersion']>=170 or PERIOD_NS[r['seconds']]!=5000),'unsupported duration or divider')
        require(('pairedArm' in r)==paired,'open both members through AB.pxduo')
        if r['probeVersion']>=118:
            require(data==json.dumps(r,sort_keys=True,separators=(',',':'),allow_nan=False).encode(),
                    'noncanonical stream header')
        if 'front' in r:
            require(type(r['front']) is dict and type(r['front'].get('fields')) is dict,
                    'missing or malformed stream front-end fields')
        if 'front' in r and not paired:
            require(set(r)=={'calibrated','card','control','origin','front','probeVersion',
                             'referenceSource','registryID','seconds','sha256','stats','summary',
                             'synchronized','timebaseVerified','trace'},'noncanonical fixed-front stream')
        if paired:
            require(108<=r['probeVersion']<=304 and
                    (r['seconds']==8 or (r['probeVersion']>=148 and r['seconds'] in (16,40,60,120,300)) or
                     (r['probeVersion']>=166 and r['seconds'] in (4,10,30)) or
                     (r['probeVersion']>=170 and r['seconds'] in (20,150)) or
                     (r['probeVersion']>=199 and r['seconds'] in FLOW_PROFILES)) and
                    set(r)-{'front','sharedStart'}=={'calibrated','card','control','origin','pairedArm','probeVersion',
                             'referenceSource','registryID','seconds','sha256','stats','summary',
                             'synchronized','timebaseVerified','trace'} and
                    data==json.dumps(r,sort_keys=True,separators=(',',':'),allow_nan=False).encode(),
                    'unsupported paired format or noncanonical report')
            begin_arm,end_arm=arm_window(r['pairedArm'])
        start_tag,active,start_delay=start_evidence(r)
        step=step_start(r)
        if step:
            start_tag=step['tag']
            require(not step.get('expired'),'quiet wait cannot contain data')
            start_delay=step['observationUS'][-3]
        if wide:
            require(not paired and r['probeVersion']>=268 and r['seconds']==1 and
                    'front' in r and not step and 'sharedStart' not in r and
                    r['front']['fields']['RingFrontKey']==1000,'wide front-end selection')
        limit=pairs(r['summary'])[11][0]
        if bulk:
            require(limit in (EIGHT_PERIOD if eight else LARGE_PERIOD if large else STANDARD_TURNS if fast_turn else FAST_PERIOD) and not paired and
                    r['probeVersion']>=bulk_version(limit) and r['seconds']==bulk_seconds(limit) and
                    'front' in r and not step and 'sharedStart' not in r and
                    r['front']['fields']['RingFrontKey']==1000,'bulk front-end selection')
        else:
            require(limit==(DOUBLE_LIMIT if wide else LIMITS[r['seconds']]),'wrong physical window count')
        ns=BULK_PERIOD[limit] if bulk else PERIOD_NS[r['seconds']]
        minimum,ceiling,deadline=flow_limits(r['seconds'])
        if fast_turn:
            minimum,deadline=bulk_version(limit),turn_deadline(limit)
            ceiling=8000*deadline//ns
        elif bulk:
            deadline=DEADLINE*ns//1000
        flow=minimum>0
        edges,parts=boundaries(stride)
        require(not flow or r['probeVersion']>=(199 if paired else minimum),'invalid circular profile')
        n=r['stats']['frames']
        require(type(n) is int and 1<=n<=limit,'wrong frame count')
        require(not flow or not any(edge<n<edge+4 for edge,_ in edges),'unfinished circular boundary')
        passed=sum(n>=edge+4 for edge,_ in edges) if flow else 0
        logical=(n-3*passed)*units
        stats=dict(frames=n,matches=n-1-passed,retainedBytes=logical*STEP)
        prev=None
        carry=b''
        emitted=0
        require(type(r['summary']) is list and len(r['summary'])==16 and
                type(r['summary'][10]) is int and 0<=r['summary'][10]<1<<64,'stream selection')
        loaded=(r['summary'][10]>>26)&63 if r['probeVersion']>=174 else 0
        received=progress=published=last_end=acked=high=total=max_us=batch=0
        margin=SPAN
        pulse=probe_fields(r) if 'pfi1' in r.get('front',{}) else None
        for i in range(n):
            tag=f"{r['card']}/{i}"
            raw=f.read(frame_length)
            require(len(raw)==frame_length,tag+' truncated')
            words=FIXED.unpack_from(raw)
            absolute=physical_start(i,flow,stride)
            offset=absolute%SPAN
            pace=parts[i][1] if flow and i in parts else absolute
            begin,end=words[2:4]
            cursor=point(words[4:10],deadline,ceiling)
            if pulse:
                require(cursor[3]==0xc03,tag+' PFI 1 input termination')
                if i==64:
                    require(last_end<=pulse['PFI1StartUS']<pulse['PFI1StopUS']<=cursor[0],
                            tag+' PFI 1 interval outside DMA gap')
            require(not step or cursor[3]==0xc03,tag+' input state on gated stream')
            require(not loaded or cursor[3]==(0xc03^loaded),tag+' changed input termination')
            ack=words[10]
            arrival,count=TAIL.unpack_from(raw,frame_length-16)
            if ns!=1000 or flow:
                require((cursor[0]+1-start_delay)*1000>=(1152+(pace+stride)//8)*ns, 'premature decimated window')
            if flow:
                require(cursor[2]-physical_start(max(i-1,0),True,stride)<SPAN-GUARD,'overwritten circular window')
            if wide:
                require(end < 1500000+((1152+(pace+stride)//8)*ns+999)//1000,'wide read lag')
            require(words[:2]==(i,offset) and last_end<=cursor[0]<=cursor[1]<=begin<end<deadline
                    and cursor[2]>=pace+size+GUARD+64 and progress<cursor[2]
                    and acked<=ack<=i<ack+slots and words[11]==start_tag
                    and received<=arrival<deadline+8000000 and i<count<=min(limit,i+slots) and published<=count,
                    tag+' progress')
            if paired:
                require(TAIL.unpack_from(raw,48)==(begin_arm,end_arm) and
                        ack==i and count==i+1 and cursor[0]>=end_arm-begin_arm,tag+' turn')
                if turns is not None:
                    turns.append((begin_arm+begin,begin_arm+end))
            elif step:
                require(TAIL.unpack_from(raw,48)==tuple(r['trace'][12:14]),tag+' changed step evidence')
            else:
                require(not any(words[12:16]),tag+' reserved')
            us=link(words[16:48],tag,size=size)
            wait=wave_at(words[16:48],words[48:],1|(offset//128<<9),tag,size=size,ring_version=r['probeVersion'])
            if wait is not None:
                seen=stats.setdefault('seekWaits',dict(count=0,firstWindow=i+1,lastWindow=i+1,maxPolls=0))
                seen.update(count=seen['count']+1,lastWindow=i+1,maxPolls=max(wait,seen['maxPolls']))
            codes=raw[320:-16]
            require(not codes[::2].translate(ALIGN).strip(b'\0') and codes!=codes[:2]*(size//2),tag+' ADC')
            if prev is not None:
                common=physical_start(i-1,flow,stride)+size-absolute
                if common:
                    require(0<common<=size and codes[:common]==prev[-common:],tag+' overlap')
                else:
                    require(flow and i in parts and parts[i][0]==2 and not offset,tag+' missing seam')
            else:
                first=cursor
                stats.update(firstProgress=cursor[2],firstEndUS=end,firstReceiveUS=arrival)
            last_end,progress,received,published,acked=end,cursor[2],arrival,count,ack
            max_us,total=max(max_us,us),total+us
            high,batch,margin=max(high,i+1-ack),max(batch,count-i),min(margin,progress-absolute-size)
            prev=codes
            digest.update(raw)
            entire.update(raw)
            if observe_frame is not None:
                # Like retained_block, publish results only after inspect
                # returns and the file-level digest has been checked.
                observe_frame(raw)
            payload,carry=logical_block(i,flow,codes,carry,stride)
            for j in range(0,len(payload),STEP):
                kept=payload[j:j+STEP]
                require(len(kept)==STEP,'wrong number of retained samples')
                emitted+=1
                retained.update(kept)
                if retained_block is not None:
                    retained_block(kept)
        require(emitted==logical and not carry,'logical window count')
        require(not f.read(1) and published==n and digest.hexdigest()==r['sha256'],'file tail or frame digest')
    stats.update(lastReceiveUS=received,lastProgress=progress,lastEndUS=last_end,peakOutstanding=high,
                 maxBatch=batch,minMargin=margin,lastAcknowledgement=acked,lastPublished=published,
                 maxMasterUS=max_us,totalMasterUS=total)
    if 'seekWaits' in stats:
        waits=r['stats'].get('seekWaits')
        require(type(waits) is dict and all(type(x) is int for x in waits.values()),'seek wait types')
    check(r['stats'],'statistics',**stats)
    require(r['stats']==stats,'extra statistics')
    delta=control(r,n,first,cursor,stats)
    if paired:
        turn=delta['RingRound']
        check(delta,'paired stream',RingSource=4 if 'front' in r else 0,RingClosed=turn,
              RingHighWater=1,RingAck=n-1,StreamDivisor=ns*5//4)
        if turn!=1:
            require(2<=turn<=4 and r['probeVersion']>=279 and r['seconds']==20 and not start_tag and
                    'sharedStart' not in r and 'front' in r and not step and not flow and
                    r['front']['fields']['RingFrontKey']==1000 and 'RingFrontGate' not in r['front']['fields'] and
                    delta['RingPrevious']>=LIMITS[20]*STEP+OVERLAP+GUARD+64, 'unsupported paired rearm')
        delta.update(RingDuo=1,RingTickets=n+1)
        if start_tag:
            delta.update(RingStart=start_tag,RingStartReady=1,RingStartClosed=1,RingStartPins=127,
                         RingStartPolls=active,RingStartPulse=int(start_tag==0x5160b440))
    details=dict(stats,elapsedUS=r['control'][3],groups=logical*STEP//8,requestedSeconds=r['seconds'],
                 stoppedEarly=n<limit,retainedSHA256=retained.hexdigest(),fileSHA256=entire.hexdigest(),
                 frameSHA256=digest.hexdigest(),finalOverlapSHA256=sha256(prev[-OVERLAP:]).hexdigest())
    if units>1:
        details.update(logicalWindows=logical,windowBytes=size)
    if flow:
        details.update(logicalWindows=logical,slotRollovers=int(passed),duplicateReads=2*passed)
    if r['probeVersion']>=86:
        details.update(divisor=delta['StreamDivisor'],nominalGroupPeriodUS=ns/1000 if ns%1000 else ns//1000)
    if r['probeVersion']>=84:
        details.update(round=delta['RingRound'],previousStop=delta['RingPrevious'],
                       retainedAtArm=r['trace'][14],stable=delta['StreamStable'])
    if r['probeVersion']>=87:
        details.update(finiteSource=delta['RingSource'],recordsAtArm=r['trace'][15])
    if 'front' in r:
        details.update(front=front_fields(r,pairs(r['summary'])[13][1]))
    if final_samples is not None:
        stop=stride
        if fast_turn and n-1 in parts:
            stop-=parts[n-1][1]%stride
        final_samples(codes[stop-STEP:stop+OVERLAP] if units>1 else codes)
    return r,delta,details


def verify_binding(root,version=83,through='live'):
    if version==87:
        if __package__:
            from .verify_routed import verify_binding as paired
        else:
            from verify_routed import verify_binding as paired
        return paired(root,version,through)
    require(version in (83,84,86) and through in ('a','stream','again-a','again','live') and
            (version>=84 or not through.startswith('again')),'unknown recording protocol')
    root=Path(root)
    pair=NativePair(version,root)
    result=pair.run()
    return finish_stream(pair,result,pair.read('host-prepared'),through,source=0)


def same(left,right):
    """Require exact JSON types, including nested booleans and integers."""
    return json.dumps(left,sort_keys=True,allow_nan=False)==json.dumps(right,sort_keys=True,allow_nan=False)


def finish_stream(pair,result,status,through,source):
    version,root=pair.version,pair.logs.parent
    require(through in ('a','stream','again-a','again','live'),'unknown stream step')
    section=result
    if source:
        require(version==87 and source==3 and result['depthBytes']==84477952 and
                all(pair.last[n]['DepthClosed']==2 for n in 'AB'),'missing dual depth receipts')
        section=result['stream']={}
    bindings=[pair.log('prepared')['bindings'][n] for n in 'AB']
    section.update(referenceSource='PXI_Clk10',synchronized=False,timebaseVerified=False,
                  calibrated=False,transport='boundedRing',cards={},bindings=bindings)
    rounds=2 if version>=84 and through in ('again-a','again','live') else 1
    for number in range(1,rounds+1):
        suffix='' if number==1 else '-'+str(number)
        directory=root/f'v{version}-ring{suffix}'
        require(same(bindings,json.loads((directory/'bindings.json').read_bytes())),'preparation binding mismatch')
        for n,rid in zip('AB',pair.ids):
            def read(label):
                return json.loads((directory/f'{n}-{label}.json').read_bytes())
            require(same(read('before'),status) and not (directory/f'{n}-INCOMPLETE.txt').exists()
                    and not (directory/f'{n}.incomplete').exists() and not (directory/f'{n}-failed.json').exists(),
                    n+' incomplete or stale start')
            report,extra,details=inspect(directory/f'{n}.pxstream')
            check(report,n,registryID=rid,card=n,probeVersion=version)
            require(same(report,read('report')),n+' stale evidence')
            check_stream_order(pair.last[n],pair.last['A'] if n=='B' else None,report['seconds'],'start' in details.get('front',{}),wide=extra.get('RingWindowBytes')==DOUBLE_SIZE,
                               bulk=extra['RingLimit'] if extra.get('RingWindowBytes') in (BULK_SIZE,LARGE_SIZE,EIGHT_SIZE) else None)
            if version>=87:
                check(extra,n,RingSource=source,StreamPrior=1 if source==3 else source)
            if number==1:
                require(not pair.last[n].keys() & extra.keys(),n+' prior stream present')
            if version>=84:
                check(extra,n,RingRound=number,RingClosed=number,RingPrevious=pair.last[n].get('StreamStable',0))
                pending=dict(pair.last[n],**extra)
                pending['RingClosed']=number-1
                during=dict(status,cards=[dict(c,probe=pending) if name==n else c
                                          for name,c in zip('AB',status['cards'])])
                require(same(during,read('after')),n+' premature closure or extra activity before receipt')
                result['hostSnapshots']+=1
            pair.last[n]=dict(pair.last[n],**extra)
            status=dict(status,cards=[dict(c,probe=pair.last[name]) for name,c in zip('AB',status['cards'])])
            phase='ring'+suffix+'-'+n.lower()
            require(same(status,read('closed' if version>=84 else 'after')),n+' mismatch at closure')
            pair.snapshot(phase,aligned=True)
            require(same(status,pair.read('host-'+phase)),n+' changed after closure')
            section['cards'][n+suffix]=details
            result['hostSnapshots']+=3
            result['independentSnapshots']+=1
            if n=='A' and number==rounds and through in ('a','again-a'):
                return result
    if through in ('stream','again'):
        return result
    for n,rid in zip('AB',pair.ids):
        check(pair.read(n+'-recheck-both'),n,registryID=rid,card=n,configStatus='0x00000020',
              done=True,pciRestored=True,sequence=3,signature='0x4F68696F',verified=True)
        pair.last[n]=dict(pair.last[n],Recheck=3)
    for phase in ('both','live'):
        pair.snapshot(phase,aligned=True)
        result['independentSnapshots']+=1
    require(same(pair.read('preflight')['chassis'],pair.read('host-live')),'last preflight changed')
    return result


if __name__=='__main__':
    cli=argparse.ArgumentParser(description=__doc__)
    cli.add_argument('root',type=Path,nargs='?',default=Path('build'))
    cli.add_argument('--version',type=int,default=83)
    cli.add_argument('--through',choices=('a','stream','again-a','again','live'),default='live')
    cli.add_argument('--file',type=Path,help='audit one direct DMA file without a session directory')
    args=cli.parse_args()
    try:
        obj=inspect(args.file)[2] if args.file else verify_binding(args.root,args.version,args.through)
        print(json.dumps(obj,indent=2))
    except (ValueError,TypeError,KeyError,OSError,IndexError) as error:
        sys.exit('invalid recording: '+str(error))
