"""Validate the two independent start receivers and their joint acknowledgements."""
import argparse
import json
from pathlib import Path
import sys

if __package__:
    from .verify_calibration import NativePair, inspect_pair, final_checks
    from .verify_session import require, check
else:
    from verify_calibration import NativePair, inspect_pair, final_checks
    from verify_session import require, check

MAX=(1<<64)-1
MASK=(1<<32)-1
LIMIT=20000
STRIDE=1<<28


def same(a,b):
    return json.dumps(a,sort_keys=True,allow_nan=False)==json.dumps(b,sort_keys=True,allow_nan=False)


def parts(v,n):
    require(type(v) is list and len(v)==n and all(type(x) is int and 0<=x<=MAX for x in v),
            'paired start word count or type')
    return [x&MASK for x in v],[x>>32 for x in v]


def profile(seconds, version):
    require(type(seconds) is int and type(version) is int and
            (seconds == 20 or (version >= 214 and seconds in (150, 900))),
            'unsupported shared start duration')
    return {20: 0, 150: 1, 900: 2}[seconds] << 24


def stream_selector(word,version,selected=None):
    require(type(word) is int and 0 <= word <= MASK and type(version) is int, "bad pulse receipt")
    if version >= 278:
        tag, second = divmod(word, 1 << 24)
        setup = {0x61:(0,0), 0x62:(2,2), 0x63:(0,0x4000),
                 0x64:(2,0x4000), 0x65:(0x4000,0x4000), 0x66:(2,0x3c076)}
        require(tag in setup and type(selected) is int and selected == second, "unconfirmed START observation")
        return setup[tag][0]
    if version<236:
        require(word in (0,2,0x4000),'unexpected packed START for a legacy stream')
        return word
    code,initial=divmod(word,65536)
    # Enumerate valid pairs independently of the C++ packer.
    valid={0x51a1:(0,),0x51a2:(2,),0x51a3:(0,2,0x4000),0x51a4:(2,)}
    require(initial in valid.get(code,()),'missing or inconsistent START setup evidence')
    return initial


def start(v,name,rid,version,seconds=20,*,stream=False,trial=None,live_frames=None,live_rearm=False):
    """Independent reconstruction of one controller's 32-word start report."""
    lo,hi=parts(v,32)
    source=name=='A'
    gates=5 if source else 3
    require(name in ('A','B') and 0<v[1]<MAX and rid==hex(v[1]) and
            type(version) is int and version>=203 and lo[0]==0x51600000+version-5 and
            hi[0]==(0x5160b440 if source else 0x5160b441),'paired start identity')
    arm,armed=v[12:14]
    begin,end=v[30:32]
    span=1200000000
    if live_frames is not None:
        require(stream and trial is None and version>=298 and type(live_frames) is int and
                1<=live_frames<=0x3fffff00,"rolling start frame count")
        span=(live_frames+2)*250000
    require(0<begin<=arm<=armed<=end and begin<end and arm<=MAX-LIMIT and armed-arm<LIMIT and
            end-begin<span,'start interval')
    prev=begin
    for i in range(5):
        offer,ack=v[2+2*i:4+2*i]
        if i<gates:
            require(prev<=offer<=ack<=end and ack-offer<(100000 if i==0 else LIMIT),
                    'out of order or expired gate')
            prev=ack
        else:
            require(offer==ack==0,'listener has source-only gates')
    require(v[3]<=arm and armed<=v[4] and arm<=prev<arm+LIMIT,'start deadline')
    waiting=v[18:21]
    moving=lo[21:24]
    cursor=hi[21:24]
    for i in range(3):
        require(waiting[i]<LIMIT and armed<=arm+waiting[i]<=v[4],'counter changed before start')
        require(moving[i]<LIMIT and v[7 if source else 5]<=arm+moving[i]<=v[8 if source else 6] and
                64<=cursor[i]<STRIDE and cursor[i]%8==0,'start cursor')
        if i:
            require(waiting[i]-waiting[i-1]>=500 and moving[i]-moving[i-1]>=500 and
                    cursor[i]>cursor[i-1],'unconfirmed progress')
    if live_rearm:
        expected=0x2003 if source else 0x3c077
        require(version>=301 and stream and live_frames is not None and
                lo[24]==0x67000000 | expected and hi[24]==expected and lo[25]==0x3c076,
                "repeated rolling START selectors")
    else:
        before=stream_selector(lo[24],version,hi[24]) if stream else lo[24]
        selected={before,0x3c076,0x3c077,0x458100 if source else 0x10108}
        if before==2:
            selected.add(3)
        if (version>=241 and source and not stream and before==2 and trial==0x5e0020030003c076
                and lo[25] in (0x3c076,0x3c077)):
            selected.add(0x2003)
        if (version>=278 and stream and source and lo[24]==0x66002003 and
                lo[25] in (0x3c076,0x3c077)):
            selected.add(0x2003)
        require(before in (0,2,0x4000) and hi[24] in selected and
                lo[25] in (before,0x4000,0x3c076,0x3c077),'start selectors')
    require(all(0<x<=0xffff and not x&256 for x in (hi[26],lo[27])),'clock or input status')
    require(3<=hi[27]<=64 and (lo[28],hi[28])==((5,32) if hi[27]==3 else (3,40)) and
            (lo[29],hi[29])==(0x3037f | profile(seconds, version),gates),'launch observations')
    if source:
        require(hi[25] in (0,0x120) and v[3]<=v[14]<=arm and lo[26]<LIMIT and
                v[5]<=arm+lo[26]<=v[15]<=v[16]<=v[6] and v[9]<=v[17]<=v[10],
                'A drive, pulse or release')
    else:
        require(hi[25]==lo[26]==0 and not any(v[14:18]),'B attempted to drive')
    return dict(waitingUS=waiting,progressUS=moving,progressBytes=cursor,pulseCount=int(source))


def gated(report, *, expired=False, table=None):
    """Reconstruct one comparator or listener receipt from the latched words."""
    version, name = report['probeVersion'], report['card']
    a = name == 'A'
    f = report['front']['fields']
    gate = report['sharedStart']
    require(type(gate) is dict and set(gate) == {'words'} and name in ('A', 'B') and
            type(version) is int and version >= 213 and
            type(f.get('RingFrontKey')) is int, 'expected centered DC front end')
    held, field = divmod(f['RingFrontKey'],65536)
    require(0 < field <= 65535 and (field == 1000 or version >= 215), 'invalid shared front selection')
    if __package__:
        from .verify_analog import unpack_sweep
    else:
        from verify_analog import unpack_sweep
    inputs = unpack_sweep(field,version)
    if field == 1000:
        source = 0x5160ba00 if a else 0x5160bb00
    else:
        source = (0x31000000 if a else 0x32000000) | field << 8
    v = gate['words']
    lo, hi = parts(v, 32)
    relative = hi[0] >> 28 in (1, 2)
    stepped = hi[0] & ~255 == (0x5160bc00 if a else 0x5160bd00)
    if stepped:
        require(version >= 225 and report['seconds'] == 20 and held == 0 and field == 1000 and
                hi[0] & 255 in (1, 2, 67, 68), 'invalid fixed paired stimulus')
        source = hi[0] & ~255
    index=held&255
    require(not held or (relative and version>=217 and 0<held<(4096 if version>=218 else 1024) and
                         (not index or 128<=index<=208 and index!=168)), 'invalid shifted front')
    load=held>>10
    if load:
        offsets=tuple(n-4 for n in divmod(index-128,9)) if index else (0,0)
        require(f.get('RingFrontTermination')==(0x0c030c03^load),'missing shared load or release')
        for i,(span,_) in enumerate(inputs):
            require(not (load>>i)&1 or span<5000 or (span==5000 and not offsets[i]),
                    'unsupported termination for this range or offset')
    else:
        require('RingFrontTermination' not in f,'unexpected shared termination')
    if relative:
        require(version >= 216 and hi[0] >> 12 == (1 if a else 2) << 16 | field,
                'wrong shared fraction role or preset')
        key = 4096 | (hi[0] & 4095)
        if __package__:
            from .verify_sense import relative_selector, settings
        else:
            from verify_sense import relative_selector, settings
        raw, channel, rising, uv, _ = relative_selector(key, inputs, single=False, held=held if a else 0)
        mv = uv/1000 if a else None
    else:
        key = hi[0] - source
        require(1 <= key <= 68, 'invalid millivolt trigger choice')
        channel, rising, mv = (key-1) & 1, ((key-1) & 2) == 0, 5*((key-1)//4-8)
        if stepped:
            key |= 0x2000
    require(0 < v[1] < MAX and hex(v[1]) == report['registryID'] and
            lo[0] == 0x51600000 + version - 5 and hi[0] == f['RingFrontGate'], 'paired edge identity')
    count, deadline = (5 if a else 4), 120000
    arm, armed = v[12:14]
    begin, end = v[30:32]
    require(0 < begin <= arm <= armed <= end < MAX-deadline and 0 < end-begin < 1200000000 and
            armed-arm < 8000 and same(report['pairedArm'], dict(beginUS=arm, endUS=armed)), 'paired edge arm')
    offers, acks = v[2:12:2], v[3:12:2]
    previous = begin
    for i, (offer, ack) in enumerate(zip(offers, acks)):
        if i >= count:
            require(offer == ack == 0, 'extra listener barrier')
        else:
            require(previous <= offer <= ack <= end and ack-offer < (deadline if i else 320000),
                    'barrier order or deadline')
            previous = ack
    require(acks[int(a)] <= arm and armed <= previous < arm+deadline and lo[26] < deadline and
            acks[1+int(a)] <= arm+lo[26] <= offers[2+int(a)], 'last quiet sample')
    initial = lo[24]
    cold = {initial, 0x3c076, 0x3c077}
    route = cold | ({0x450148, 0x46} if a else {0x10108})
    if initial == 2:
        route.add(3)
    require(initial in (0, 2, 0x4000) and hi[24] in route and lo[25] in cold | {0x4000} and
            (hi[26] & 65535) == (lo[27] & 65535) == (0xc03^load) and (lo[29], hi[29]) == (0x3037f | profile(report['seconds'], version), count | (held<<16)),
            'route, clock or isolated backplane state')
    low, high = hi[26] >> 16, lo[27] >> 16
    require(f['RingFrontLevel'] == low | (high << 16), 'wrong comparator publication')
    first, detected, waits = lo[28] & 255, (lo[28] >> 8) & 255, lo[28] >> 16
    if a:
        span, band = inputs[channel]
        require(relative or abs(mv) <= min(40, span//125*5), 'trigger outside selected A range')
        require(1024 <= low <= 3072 and 1024 <= high <= 3072 and low != high and
                hi[25] in (0, 0x120) and acks[0] <= v[14] <= offers[1] and acks[3] <= v[17] <= offers[4] and
                1 <= waits <= 20 and arm+lo[26] <= v[15] <= end and
                v[15]+waits*2000 <= v[16] <= arm+lo[21], 'comparator select, wait or release')
        require((waits == 20 and detected == 2) if expired else (detected == 3 or detected == first == 5),
                'edge and stop disagree')
        if table is not None:
            if __package__:
                from .verify_analog import coefficients, full_width_mv
            else:
                from verify_analog import coefficients, full_width_mv
            if relative:
                config, _, _, _ = settings(table, inputs[0][0], raw, inputs[0][1], version=version,
                                            other=inputs[1] if inputs[1]!=inputs[0] else None, receive=True)
                levels = [config['lowDAC'], config['highDAC']]
            else:
                _, levels = coefficients(table, channel, rising, level_mv=mv, version=version, band=band,
                                         range_mv=span, width_mv=full_width_mv(version,span))
            require(list(levels) == [low, high], 'comparator disagrees with A calibration')
    else:
        require(not any(v[14:18]) and low == high == waits == detected == hi[25] == 0,
                'listener has drive, comparator or pulse evidence')
    polls, seen = hi[27], hi[28]
    if stepped and a:
        prime, polls = divmod(polls, 256)
        other, seen = divmod(seen, 512)
        require(2 <= waits <= 20 and 60000 <= prime < 100000 and begin+prime <= offers[0] and
                other < deadline and v[15]+32000 <= arm+other and
                arm+other+30000+(waits-1)*2000 <= v[16], 'missing or premature paired bias change')
    require((seen, first, polls) == (0x104, 2, 3) if expired else
            ((seen, first, polls) == (32, 5, 3) or (seen, first) == (40, 3) and 4 <= polls <= 64),
            'counter status or settling poll count')
    for j in range(3):
        before, after, raw = v[18+j], lo[21+j], hi[21+j]
        require(max(before, after) < deadline and armed <= arm+before <= offers[1+int(a)] and
                acks[2] <= arm+after <= offers[3] and
                (raw == 0 if expired else 64 <= raw < STRIDE and raw % 8 == 0), 'start evidence')
        if j:
            require(before >= v[17+j]+500 and after >= lo[20+j]+500 and (expired or raw > hi[20+j]),
                    'unstable advancing or quiet cursor')
    return dict(tag=hi[0], comparatorKey=key, channel=channel, rising=rising, levelMV=mv, source='A',
                role=name, levels=[low, high], expired=expired, elapsedUS=end-begin, stagedUS=0,
                polls=polls, checks=waits, observationUS=lo[21:24], progressBytes=hi[21:24],
                pulseCount=0, lastAckUS=previous, driveReleased=a)


def gated_order(reports, *, expired=False):
    a, b = reports
    sa, sb = (gated(r, expired=expired) for r in reports)
    x, y = (r['sharedStart']['words'] for r in reports)
    require(a['seconds'] == b['seconds'] and sa['role'] == 'A' and sb['role'] == 'B' and sa['comparatorKey'] == sb['comparatorKey'] and
            a['probeVersion'] == b['probeVersion'] and a['origin'] == b['origin'] and x[1] != y[1] and
            a['front']['binding'] != b['front']['binding'] and y[13] <= x[12] and x[13]-y[12] < 8000,
            'mixed cards or edge settings')
    for j in range(4):
        require(y[2+2*j] <= x[3+2*j] and x[4+2*j] <= y[3+2*j],
                'barrier acknowledged before peer offer')
    return dict(route='PXI_Trig0', source='A', pulses=0, pulseWritesUS=0, waitAfterBArmUS=x[15]-y[13],
                comparatorKey=sa['comparatorKey'])


def decode(v,name,rid,version):
    lo,hi=parts(v,48)
    status=start(v[:32],name,rid,version,trial=v[46])
    require(v[32:34]==v[:2] and lo[34]==0x7c7f and v[31]-v[30]<=hi[34]<350000 and
            1<=lo[35]<=2048 and 1<=hi[35]<=1024 and lo[36]==hi[36]==0xffff,'start cleanup')
    require(lo[37]==hi[37] in (0,4) and lo[38]==hi[38] in (0,2) and
            (lo[39],hi[39])==(6250,0xd3) and lo[40]==hi[40]==1,'residual changes')
    if version>=233:
        tag = (0x5e000000 | hi[24]) if version>=241 else 0x5160b443
        require(hi[46]==tag and lo[24] in (0,2,0x4000) and
                (lo[46] in (lo[24],0x4000) or (lo[24],lo[46])==(2,0x3c076)),
                'start selector changed during setup')
    else:
        require(v[46]==0,'unexpected pre-v233 setup receipt')
    require(status['progressBytes'][-1]<=v[41]==v[42]<STRIDE and v[41]%8==0 and
            v[43:46]==[0,0,4<<32|15] and v[47]==10<<32,'controller did not stop or started transfer')
    return dict(card=name,registryID=rid,words=v,stoppedBytes=v[41],**status)


def order(a,b):
    """All times share the same Mac monotonic timebase. No phase estimate."""
    require((a[0]&MASK)==(b[0]&MASK) and a[1]!=b[1],"inconsistent pair")
    require(b[2]<=a[3] and a[4]<=b[3] and b[4]<=a[5] and a[6]<=b[5] and
            b[6]<=a[9] and a[10]<=b[7],"crossed handoffs")
    require(a[12]<=b[12]<=b[13]<=a[15] and b[13]-a[12]<8000 and
            a[17]>=b[12]+(b[23]&MASK),"pulse before listener or premature release")
    return dict(pulseWritesUS=a[16]-a[15],waitAfterBArmUS=a[15]-b[13],phaseVerified=False)


def verify(report,*,ids=None,version=None):
    require(type(report) is dict and type(report['cards']) is list and len(report['cards'])==2,
            'two start receivers required')
    cards=report['cards']
    for card in cards:
        parts(card['words'],48)
    if version is None:
        version=(cards[0]['words'][0]&MASK)-0x51600000+5
    if ids is None:
        ids=[c['registryID'] for c in cards]
    require(len(ids)==2 and ids[0]!=ids[1],'receiver identities')
    receipts=[decode(r['words'],n,rid,version) for n,rid,r in zip('AB',ids,cards)]
    timing=order(*[r['words'] for r in receipts])
    require(same(report,dict(cards=receipts,waveformBytes=0,**timing)),'host start evidence')
    return dict(cards=[{k:v for k,v in r.items() if k!='words'} for r in receipts],waveformBytes=0,**timing)


def published(r):
    lo,hi=parts(r['words'],48)
    pulse=r['pulseCount']
    fields=dict(Ready=1,Stage=10,Failure=0,At=0,Observed=0,Source=pulse,Before=lo[24],
                Selected=hi[24],Released=lo[25],Echo=hi[25],Driven=pulse,Disabled=pulse,
                Pulsed=pulse,Pins=127,Quiet=3,Progress=3,Gates=hi[29],Polls=hi[27],Seen=hi[28],
                Final=1,Flags=lo[34],Raw=r['stoppedBytes'],Reads=lo[35],Writes=hi[35],Elapsed=hi[34])
    if lo[0]>=0x516000e4:
        fields['AfterSetup']=lo[46]
    if lo[0]>=0x516000ec:
        fields['Confirm']=hi[46]&0xffffff
    return {'Launch'+k:v for k,v in fields.items()}


def check_predecessor(initial,rows,ids,version):
    check(initial,'ScopeDesk',applicationVersion=version,installedHost=True,ready=True,transport='inProcess',
          tables=2,adjusted=0,reports=0,edgeWindows=0,frontResponses=[])
    require(set(initial)=={'applicationVersion','transport','installedHost','ready','tables','adjusted',
                           'reports','edgeWindows','frontResponses','screening','endpoints'} and
            same(initial['endpoints'],[dict(port=i+2,registryID=k,version=version) for i,k in enumerate(ids)]) and
            [r['card'] for r in initial['screening']]==list('AB'),'fresh calibration screens')
    for name in 'AB':
        old=rows[name]
        check(old,name,PCICommand=0,ProbeVersion=version,Recheck=2,CalReady=1,CalRestored=1,CalMatched=63)
        require(not any(k.startswith(('Launch','Trim','Tick','Analog','Edge','Fast','Sense','Input','Joint',
                                      'Ring','Cross','Stream','Record','Depth','Manual','Burst')) for k in old),
                'unexpected acquisition before start')


def stopped_233(p, result):
    """Match both first v233 failures before the only possible line drive."""
    marker = p.path('AB-start')
    require(p.version == 233 and marker.is_file() and not marker.is_symlink() and
            marker.stat().st_size == 0, 'unexpected v233 pulse receipt')
    for key in ('AB-start-cache', 'desk-start', 'AB-start-verified', 'AB-duo', 'duo', 'host-duo',
                'A-recheck-both', 'B-recheck-both', 'preflight', 'both', 'live', 'host-both',
                'host-live', 'AB-gate', 'AB-gate-cache', 'desk-joint-gate', 'A-comparator-start',
                'B-comparator-start', 'A-burst-desk', 'B-burst-desk', 'desk-burst'):
        q = p.path(key)
        require(not q.exists() and not q.is_symlink(), 'activity after v233 refusal')
    for key, suffix in [('AB', '.pxduo'), ('A', '.pxstream'), ('B', '.pxstream')]:
        q = p.path(key, suffix)
        require(not q.exists() and not q.is_symlink(), 'unexpected v233 recording')
    check_predecessor(p.read('desk-start-before'), p.last, p.ids, p.version)
    common = dict(LaunchBefore=2, LaunchAfterSetup=0x3c076, LaunchReleased=0x3c076,
                  LaunchEcho=0, LaunchSeen=0, LaunchQuiet=0, LaunchDriven=0, LaunchFinal=1,
                  LaunchPolls=0, LaunchDisabled=0, LaunchFlags=0x7c1f, LaunchPulsed=0,
                  LaunchRaw=MASK, LaunchProgress=0, LaunchReady=0, LaunchGates=0)
    failed = {
        'A': dict(common, LaunchSource=1, LaunchStage=2, LaunchFailure=10, LaunchAt=0x20a50,
                  LaunchSelected=0x2003, LaunchObserved=0x2003, LaunchPins=1,
                  LaunchReads=178, LaunchWrites=50, LaunchElapsed=0xf61),
        'B': dict(common, LaunchSource=0, LaunchStage=3, LaunchFailure=1, LaunchAt=0x20a10,
                  LaunchSelected=0x3c077, LaunchObserved=0, LaunchPins=3,
                  LaunchReads=183, LaunchWrites=49, LaunchElapsed=0x1523),
    }
    expected = {card: dict(p.last[card], **fields) for card, fields in failed.items()}
    p.last.update(expected)
    p.snapshot('paired-start', aligned=True)
    require(same(p.last, expected), 'v233 registry or recovery changed')
    result.update(completed=False, stoppedAt='paired-start', startStop=failed, armed=False,
                  pulseCount=0, waveformBytes=0, phaseVerified=False, externalStartVerified=False,
                  pinOutputTested=False, independentSnapshots=result['independentSnapshots']+1)
    return result


def stopped_225(p,result):
    """Only the two signed v225 preselection refusals. Never infer a pulse from a stop."""
    phase='paired-start'
    marker=p.path('AB-start')
    require(p.version==225 and marker.is_file() and not marker.is_symlink()
            and marker.stat().st_size==0,'expected the empty v225 start output')
    for key in ('AB-start-cache','desk-start','AB-start-verified','AB-duo','duo','host-duo',
                'A-recheck-both','B-recheck-both','preflight','both','live','host-both','host-live'):
        q=p.path(key)
        require(not q.exists() and not q.is_symlink(),'unexpected action after v225 stop')
    check_predecessor(p.read('desk-start-before'),p.last,p.ids,p.version)
    failed={}
    expected={}
    for name in 'AB':
        fields=dict(LaunchFailure=5,LaunchReleased=MASK,LaunchBefore=0x3c076,LaunchEcho=0,
                    LaunchSeen=0,LaunchSource=int(name=='A'),LaunchQuiet=0,LaunchObserved=0x3c076,
                    LaunchDriven=0,LaunchFinal=1,LaunchAt=0x20a50,LaunchReads=180,LaunchPolls=0,
                    LaunchElapsed=3989,LaunchDisabled=0,LaunchSelected=MASK,LaunchFlags=0x7c1f,
                    LaunchPins=1,LaunchPulsed=0,LaunchWrites=45,LaunchStage=1,LaunchRaw=MASK,
                    LaunchProgress=0,LaunchReady=0,LaunchGates=0)
        failed[name]=fields
        expected[name]=dict(p.last[name],**fields)
    p.last.update(expected)
    p.snapshot(phase,aligned=True)
    require(same(p.last,expected),'unexpected v225 registry or recovery state')
    result.update(completed=False,stoppedAt=phase,startStop=failed,armed=False,
                  pulseCount=0,waveformBytes=0,phaseVerified=False,externalStartVerified=False,
                  independentSnapshots=result['independentSnapshots']+1)
    return result


def check_pair(initial,rows,report,cache,desk,ids,version):
    """Produce the only permitted two-card change in registry state."""
    check_predecessor(initial,rows,ids,version)
    evidence=verify(report,ids=ids,version=version)
    require(same(cache,report) and same(desk,dict(initial,startCheck=report)),
            'paired start did not match the two immutable caches')
    expected={}
    for name,r in zip('AB',report['cards']):
        expected[name]=dict(rows[name],**published(r))
    return expected,evidence


def verify_binding(root,version,through='live'):
    require(type(version) is int and version>=203 and through in ('paired-start','live'),'start protocol')
    p=NativePair(version,Path(root))
    result=p.run()
    inspect_pair(p,result)
    if version==233:
        return stopped_233(p,result)
    if version==225:
        return stopped_225(p,result)
    expected,evidence=check_pair(p.read('desk-start-before'),p.last,p.read('AB-start'),
                                 p.read('AB-start-cache'),p.read('desk-start'),p.ids,version)
    p.last.update(expected)
    p.snapshot('paired-start',aligned=True)
    require(same(p.last,expected),'paired start registry')
    result.update(pairedStart=evidence,externalStartVerified=False,pinOutputTested=False,
                  independentSnapshots=result['independentSnapshots']+1)
    return final_checks(p,result) if through=='live' else result


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('receipt',type=Path)
    parser.add_argument('--version',type=int,help='validate a session directory')
    parser.add_argument('--through',choices=('paired-start','live'),default='live')
    args=parser.parse_args()
    try:
        if args.version is None and args.through!='live':
            parser.error('--through requires --version')
        result=verify(json.loads(args.receipt.read_bytes())) if args.version is None else \
            verify_binding(args.receipt,args.version,args.through)
        print(json.dumps(result,indent=2,sort_keys=True))
    except (OSError,ValueError,KeyError,TypeError) as e:
        sys.exit('Invalid paired start: '+str(e))
