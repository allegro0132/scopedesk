"""Offline verification of overlapping windows from one armed PXIe-5160 slot."""
from hashlib import sha256
import struct
import json
from pathlib import Path

if __package__:
    from .verify_session import require, check, check_wave
else:
    from verify_session import require, check, check_wave

VERSIONS = {62: (4, False, 262144, 20000, 16384),
            63: (4, True, 262144, 25000, 30720),
            64: (16, True, 1048576, 95000, 30720),
            65: (16, True, 1048576, 95000, 30720),
            66: (264, True, 16777216, 1300000, 30720),
            67: (264, True, 16777216, 1300000, 30720),
            68: (264, True, 16777216, 1300000, 30720),
            69: (264, True, 16777216, 1300000, 30720),
            70: (264, True, 16777216, 1300000, 30720)}
VERSIONS.update(dict.fromkeys(range(71,88), VERSIONS[70]))
BIAS = {64: 1, 65: 2}
MARGIN, OVERLAP = 4096, 256


def pair(word):
    require(type(word) is int and 0 <= word < 2**64, 'invalid scalar')
    return word & 0xffffffff, word >> 32


def point(words):
    (a, b), (raw, done), (state, status) = map(pair, words)
    return dict(beforeUS=a, afterUS=b, rawBytes=raw, completedRecords=done, state=state, status=status)


def properties(report):
    values = dict(StreamReady=1, StreamFailure=0, StreamFlags=0x7c7f, StreamEntered=report['entered'],
                StreamCompleted=report['completed'], StreamMatches=report['matched'], StreamDivisor=1250,
                StreamReads=report['registerReads'], StreamWrites=report['registerWrites'],
                StreamIdle=1, StreamStopped=65535, StreamStable=report['stablePosition'],
                StreamRetained=0, StreamRestored=1)
    if 'priorFiniteRounds' in report:
        values['StreamPrior']=report['priorFiniteRounds']
    if report.get('reason')=='finalPointerPollBudget':
        values.update(StreamReady=0,StreamFailure=7,StreamBias=0)
    if report.get('reason')=='activeSeekRejected':
        values.update(StreamReady=0,StreamFailure=1,StreamBias=0)
    if 'biasMidpointCommanded' in report:
        values['StreamBias'] = pair(report['trace'][8])[0]>>8 & 15
    return values


def valid_point(p,name,span,deadline):
    check(p, name, state=5, completedRecords=0)
    require(all(type(v) is int and 0 <= v <= 0xffffffff for v in p.values()) and
            not p['status'] & 256 and p['beforeUS'] <= p['afterUS'] < deadline and
            64 <= p['rawBytes'] < span-MARGIN, name+' active cursor')

def validate_window(block,name,rid,version,i,previous,tail):
    n, normal, span, deadline, step = VERSIONS[version]
    require(0<=i<n,name+' window index')
    window=step+OVERLAP
    key = f'{name} window {i}'
    check(block, key, index=i)
    a, b, w = block['before'], block['after'], block['wave']
    valid_point(a,name,span,deadline)
    valid_point(b,name,span,deadline)
    require((a == previous if i else a['rawBytes'] > previous['rawBytes'] and
             a['beforeUS'] >= previous['afterUS']) and
            64+i*step+window+MARGIN <= a['rawBytes'] < b['rawBytes'] and
            a['afterUS'] <= block['beginUS'] < block['endUS'] <= b['beforeUS'], key+' write pointer')
    check(w, key, normalADC=normal, signed10Aligned=True)
    raw = check_wave(w, key, name, rid, size=window, record=1, stride=span, normal=normal,
                     seek=i*step, seek_pair=True)
    require((version>=69 or w['firstSeekState'] != '0x00000093' and w['memoryState'][0] != '0x00000093') and
            w['dma']['elapsedUS'] <= block['endUS']-block['beginUS'], key+' read time or memory status')
    require(not i or tail == raw[:OVERLAP], key+' discontinuity')
    return raw


def validate(report, name, rid, version):
    n, normal, span, deadline, step = VERSIONS[version]
    window = step+OVERLAP
    bias=BIAS.get(version,0)
    if bias:
        check(report,name,biasChannel=bias-1,biasMidpointCommanded=True)
    elif version>=64:
        require('biasChannel' not in report and report['biasMidpointCommanded'] is False,name+' offset')
    size = step*n

    check(report, name, card=name, registryID=rid, verified=True, driverVerified=True,
          entered=n, completed=n, matched=n-1, divisor=1250, retainedBytes=size,
          normalADC=normal, synchronized=False, calibrated=False, timebaseVerified=False, rejected=[])
    s, v, t = (report[k] for k in ('summary', 'control', 'trace'))
    require(all(len(w) == 16 and all(type(x) is int and 0 <= x < 2**64 for x in w)
                for w in (s, v, t)), name+' metadata size')
    stopped, stable = pair(s[2])
    check(report, name, stoppedPosition=stopped, stablePosition=stable, fresh=point(s[6:9]))
    require([pair(x) for x in s[:6]] == [(n,n), (n-1,1), (stable,stable), (1250,int(normal)),
                                         (step,OVERLAP), (span,deadline)] and not any(s[(11 if version>=70 else 10):]), name+' summary')
    (polls, mask), (idle, serial), (config, command) = map(pair, (v[7], t[4], t[5]))
    time, code = pair(v[3])
    reads, writes = pair(v[2])
    check(report, name, registerReads=reads, registerWrites=writes, elapsedUS=time)
    max_polls, max_reads, max_writes = (320,3072,1728) if n==264 else (128,2304,1120)
    prior=0
    if version>=70:
        prior=report['priorFiniteRounds']
        require(type(prior) is int and 0<=prior<=2 and s[10]==prior,name+' prior finite rounds')
    if version>=67:
        initial,cursors=pair(s[9])
        max_polls,max_writes=128+n+1,1872
        check(report,name,startupPolls=initial,cursorPolls=cursors)
        require(1<=initial<=128 and cursors==n+1 and polls==initial+cursors and
                (pair(t[10]),pair(t[9])[0],mask,pair(v[5])[1])==
                (((0x105,0),1,32,5) if initial==1 else ((0x103,initial*256+5),2,40,3))
                and not any(t[11:14]),name+' split poll budgets')
    else:
        require(not s[9],name+' unused poll field')
    require(not code and command & 3 == 2 and n+2 <= polls <= max_polls and 3 <= idle <= 384 and
            serial >= 4+(12 if bias else 0) and config >= 4 and reads == 92+5*(n+1)+polls+idle+serial+config <= max_reads and
            writes == 48+n+1+(14 if bias else 0)+2*(polls+idle) <= max_writes, name+' I/O budget')
    require(pair(v[0]) == (0,10) and pair(v[1]) == (0x7c7f,1) and v[4] == 0 and
            pair(v[5]) in ((1,3),(1,5)) and pair(v[6]) == (5,1) and mask in (32,40) and
            pair(v[13]) == (211,0) and pair(v[14]) == (65535,65535) and
            all(x in (0x402,0x40402) for x in pair(v[15])), name+' status')
    mode, final = pair(t[0])
    event, routed = pair(t[1])
    restored, memory = pair(t[2])
    require(mode == final and mode in (0,4) and event == restored and event in (0,2) and
            routed == 16 and memory in (0x13,0xd3) and pair(t[3]) == (0x8e0,0x80000440) and
            pair(t[6]) == (2048,span) and pair(t[7]) == (1250,step) and t[8] == (0xf004 | ((bias|12)<<8 if bias else 0)) and
            not pair(t[9])[1] and t[14]==0 and
            (t[15]==0 or prior and t[15]==2), name+' cleanup')
    fresh = report['fresh']
    valid_point(fresh,name,span,deadline)
    require(fresh['rawBytes'] < 64+window+MARGIN and len(report['windows']) == n, name+' fresh prefix')
    previous, tail = fresh, b''
    payload, windows = bytearray(), []
    for i, block in enumerate(report['windows']):
        raw=validate_window(block,name,rid,version,i,previous,tail)
        w,b=block['wave'],block['after']
        payload.extend(raw[:step])
        tail = raw[step:]
        earlier = {k:x for k,x in w.items() if k != 'rawWords16'}
        earlier.update(sha256=sha256(raw).hexdigest())
        windows.append(dict(block, wave=earlier))
        previous = b
    require(previous['afterUS'] <= time and previous['rawBytes'] <= stable < span and
            v[8:12] == [windows[0]['before']['rawBytes'],0,previous['rawBytes'],0] and
            pair(v[12]) == (previous['status'],1250), name+' final cursor')
    compact = dict(report, windows=windows, sha256=sha256(payload).hexdigest(),
                   tailSHA256=sha256(tail).hexdigest(), overlapBytes=OVERLAP, groups=len(payload)//8)
    return compact, bytes(payload), tail


def reconstruct(root, version, name, compact):
    """Recover every original window from the retained bytes and final suffix."""
    root=Path(root)
    n, _, _, _, step=VERSIONS[version]
    raw=(root/f'v{version}-{name}-blocks.raw').read_bytes()
    tail=(root/f'v{version}-{name}-tail.raw').read_bytes()
    require(len(raw)==n*step and len(tail)==OVERLAP, name+' raw sizes')
    joined=raw+tail
    windows=[]
    for i,b in enumerate(compact['windows']):
        samples=joined[i*step:(i+1)*step+OVERLAP]
        words=list(struct.unpack(f'<{len(samples)//2}H',samples))
        windows.append(dict(b,wave=dict(b['wave'],rawWords16=words)))
    report, payload, end=validate(dict(compact,windows=windows),name,compact['registryID'],version)
    # A direct Swift export retains empty arrays after moving the words to
    # the binary files. No sample payload may be smuggled into the index.
    if all(b['wave'].get('rawWords16')==[] for b in compact['windows']):
        for b in report['windows']:
            b['wave']['rawWords16']=[]
    require(report==compact and (payload,end)==(raw,tail), name+' reconstructed evidence')
    return raw,tail


def extract(root, version, name):
    """Use only the initial report. Never invoke a device method."""
    require(name in ('A', 'B') and version in VERSIONS, 'unknown stream')
    root = Path(root)
    prefix = f'v{version}-'

    def read(key):
        return json.loads((root / (prefix+key+'.json')).read_bytes())

    phase = 'stream-'+name.lower()
    current = read(phase)['cards']
    host = read('host-'+phase)['cards']
    initial = read('stamp-b' if name=='A' else 'stream-a')['cards']
    require(len(current) == len(host) == len(initial) == 2, 'expected two boards')
    rid = initial['AB'.index(name)]['registry_id']
    record, data, tail = validate(read(name+'-stream'), name, rid, version)
    for i, role in enumerate('AB'):
        old = initial[i]
        probe = current[i]['probe']
        change = properties(record) if name == role else {}
        require(not old['probe'].keys() & change.keys(), role+' previously run')
        require(current[i] == dict(old, probe={**old['probe'], **change}), role+' unexpected state')
        check(probe, role, ProbeVersion=version, PCICommand=0, StampReady=1, StampRestored=1)
        check(host[i], role, registryID=int(old['registry_id'], 16), probe=probe)
    for label, raw in (('blocks',data), ('tail',tail)):
        with (root / f'{prefix}{name}-{label}.raw').open('xb') as out:
            out.write(raw)
    return record

def final_poll_timeout(root, rid):
    """v66 B ran out of the shared poll budget after 264 validated readouts."""
    source=(root/'v66-B-stream.json').read_bytes()
    digest=sha256(source).hexdigest()
    require(digest=='aa670fe7b7f46236650afecfa756b32aef26faa869bb5c38741bee51ed3e9850',
            'original B timeout report')
    report=json.loads(source)
    check(report,'v66 B',card='B',registryID=rid,verified=False,driverVerified=False,normalADC=True,
          biasMidpointCommanded=False,entered=264,completed=264,matched=263,windows=[],retainedBytes=0,
          elapsedUS=1020777,registerReads=1828,registerWrites=958,stablePosition=0,stoppedPosition=0)
    v,t,s=report['control'],report['trace'],report['summary']
    require(pair(v[0])==(7,7) and pair(v[1])==(0x7c7f,0) and pair(v[2])==(1828,958) and
            pair(v[6])==(5,1) and pair(v[7])==(320,40) and v[8:12]==[2**64-1]*4 and
            pair(v[14])==(65535,65535) and pair(t[3])==(0x8e0,0x80000440) and
            pair(t[4])==(4,33) and pair(t[10])==(0x103,0x3805) and
            pair(s[1])==(263,0) and len(report['rejected'])==264,'timeout and clean stop')
    previous=report['fresh']
    valid_point(previous,'B',16777216,1300000)
    for i,row in enumerate(report['rejected']):
        p,l,d=(row[k] for k in ('progress','link','details'))
        before,after=point(p[2:5]),point(p[5:8])
        valid_point(before,'B',16777216,1300000)
        begin,end=pair(p[1])
        require(pair(p[0])==(i,i*30720) and (before==previous if i else before['rawBytes']>previous['rawBytes'])
                and before['rawBytes']>=(i+1)*30720+4416 and before['afterUS']<=begin<end,
                'v66 B timing')
        require(pair(l[0])==(0,12) and pair(l[1])==(0xeff,1) and pair(l[2])==(3,3) and not l[5]
                and pair(l[6])==(65535,65535) and l[11]==30976 and l[15]==0 and
                pair(d[0])==(4095,1|((i*30720//128)<<16)) and pair(d[10])==(0,30976)
                and pair(d[15])==(30976,65536),'v66 B DMA')
        if i<263:
            valid_point(after,'B',16777216,1300000)
            require(end<=after['beforeUS'] and after['rawBytes']>before['rawBytes'],'v66 B cursor')
        else:
            require(not any(p[5:]),'unexpected final observation')
        previous=after
    return dict(verified=False,reason='finalPointerPollBudget',reportSHA256=digest,entered=264,completed=264,
                matched=263,retainedBytes=0,stablePosition=0,registerReads=1828,registerWrites=958,
                elapsedUS=1020777,firstArmedPoll=56,polls=320,missingFinalCursor=True,flags=0x7c7f,
                busMasterRestored=True,allEnginesStopped=True)


def active_seek_rejected(root, rid):
    """v68 B rejected a previously unlisted first seek status before enabling DMA."""
    source=(root/'v68-B-stream.json').read_bytes()
    digest=sha256(source).hexdigest()
    require(digest=='201925459201b9318534e82ab5c03219fddc097174db6c8ae57c07897db083e9',
            'original active seek report')
    report=json.loads(source)
    check(report,'v68 B',card='B',registryID=rid,verified=False,driverVerified=False,normalADC=True,
          biasMidpointCommanded=False,entered=1,completed=0,matched=0,windows=[],retainedBytes=0,
          elapsedUS=9988,registerReads=252,registerWrites=167,stablePosition=0,stoppedPosition=0,
          startupPolls=55,cursorPolls=1)
    v,t,s=report['control'],report['trace'],report['summary']
    require(pair(v[0])==(1,7) and pair(v[1])==(0x7c7f,0) and pair(v[2])==(252,167) and
            pair(v[6])==(5,1) and v[8:12]==[2**64-1]*4 and pair(v[14])==(65535,65535)
            and pair(t[3])==(0x8e0,0x80000440) and pair(t[4])==(4,33)
            and pair(t[10])==(0x103,0x3705) and pair(s[0])==(1,0) and len(report['rejected'])==1,
            'v68 B did not cleanly abort')
    p,l,d=(report['rejected'][0][key] for key in ('progress','link','details'))
    fresh,before=report['fresh'],point(p[2:5])
    for cursor in (fresh,before):
        valid_point(cursor,'B',16777216,1300000)
    require(fresh['rawBytes']==8256 and before['rawBytes']==41024 and p[0]==0 and
            fresh['afterUS']<=before['beforeUS']<=before['afterUS']<=pair(p[1])[0] and
            not any(p[5:]), 'v68 B pre-seek progress')
    require(pair(l[0])==(28,13) and pair(l[1])==(0xc0,0) and pair(l[2])==(3,3)
            and pair(l[5])==(0x21030,0x93) and pair(l[6])==(65535,0) and not any(l[13:])
            and pair(d[0])==(0x481,0) and pair(d[6])==(1,0x93) and d[10]==0
            and pair(d[15])==(30976,65536), 'v68 B pre-master rejection')
    return dict(verified=False,reason='activeSeekRejected',reportSHA256=digest,entered=1,completed=0,
                matched=0,retainedBytes=0,stablePosition=0,registerReads=252,registerWrites=167,
                elapsedUS=9988,flags=0x7c7f,controller=0x93,failedOffset=0x21030,
                waveBusMasterEnabled=False,busMasterRestored=True,allEnginesStopped=True)

