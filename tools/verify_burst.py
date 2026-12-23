"""Validate one SD200B01 disconnected four-comparator-reference self-test.

This module reads saved evidence only. No NI installation or PCI access.
"""
import argparse
from io import BytesIO
import os
from uuid import UUID
from hashlib import sha256
import json
from pathlib import Path
import struct

if __package__:
    from . import verify_analog as analog
    from .verify_input import centered_header, require, identical
    from .verify_full_analog import HEADER, PAGE, PRE, SLOT, event_payload, read_pages
else:
    import verify_analog as analog
    from verify_input import centered_header, require, identical
    from verify_full_analog import HEADER, PAGE, PRE, SLOT, event_payload, read_pages

MAGIC = b'SD200B01'
SIZES = {HEADER + 53*n*PAGE: n for n in (4,8,16)}
SIZE = HEADER + 212*PAGE
MASK = (1 << 32)-1


def returns(data, channel, rising, up, down, range_mv=1000, band=20, *, pilot=False):
    # Read the signed offset characteristic through its own selector.
    # The three intermediate steps avoid a large reversal through midscale.
    cells, controls = analog._cell_positions()
    key = lambda field: analog.Key(field, channel, 4, analog.HIGH_Z, analog.DC, band, range_mv)
    mid, = struct.unpack_from('<I', data, cells[key(11)])
    zero, = struct.unpack_from('<f', data, cells[key(13)])
    factor = range_mv/1000.
    coord = (114, ((0x40, 1.e6), (0x58, factor), (0xb0, channel*2)))
    slope, = struct.unpack_from('<f', data, controls[coord])
    values = []
    fractions = {2000: (.0275, -.025, -.075), 5000: (.05, -.0125, -.075)}
    if pilot:
        require((channel, rising, range_mv, band) == (1, True, 1000, 300), 'pilot return path')
        fractions[1000] = (.042, .004, -.057)
    for voltage in fractions.get(range_mv, (.0625, -.025, -.0875)):
        target = factor*(-voltage if rising else voltage)
        dac = int((zero-target)*slope + mid + 0.5)
        require(8192 <= dac <= 57344 and abs((mid-dac)/slope+zero-target) <= .001*factor, 'return DAC')
        values.append(dac)
    order = [up, *values, down] if rising else [down, *values, up]
    require(all((a>b if rising else a<b) for a, b in zip(order, order[1:])), 'reverse step order')
    if range_mv in fractions:
        limits = (332,152,244,272) if pilot else (390,210,200,200) if range_mv == 2000 else (300,250,250,200)
        require(all(abs(a-b)*1000 <= limit*(up-down+1)+1000
                    for a,b,limit in zip(order,order[1:],limits)), 'excessive step through midscale')
    return values


def decode(v, data, name, rid, version, transfers, *, resumed=False, paired=False):
    require(name in ('A', 'B') and type(version) is int and 185 <= version <= analog.SUPPORTED_PRESET_VERSION
            and type(rid) is str and 0 < int(rid,16) < 1 << 64 and hex(int(rid,16)) == rid
            and type(v) is list and len(v) == 16 and all(type(x) is int and 0 <= x < 1 << 64 for x in v)
            and type(transfers) is int, 'self-test context')
    a, b = [x&MASK for x in v], [x>>32 for x in v]
    count = {0x5160b304:4,0x5160b308:8,0x5160b310:16}.get(b[0])
    require(count and (count==4 or version>=239) and 689*count <= transfers <= 692*count,
            'self-test depth or transfer count')
    extra = count-4
    moves = 5*(count-2)
    points = 6*count-2
    choice = a[2]
    require(1 <= choice <= 68 and (version >= 232 or choice == (36 if name == 'B' else 33)),
            'invalid self-test trigger for this version')
    step, selector = divmod(choice-1, 4)
    i, rising, level = selector & 1, selector < 2, (step-8)*5
    require(a[0] == 0x51600000+version-5 and v[1] == int(rid,16)
            and (version >= 254 or b[2] == 1000), 'self-test API or comparator')
    mv, band = analog.unpack_preset(b[2], version)
    writes, commands, delay, caps = analog.serial_budget(data, version, 'edge', int(not rising), mv, band=band)
    pilot = paired and version >= 303 and b[2] == 0x83e8
    require(not pilot or (name == 'A' and count == 4 and choice == 34), 'pilot comparator')
    width = 60 if pilot else analog.full_width_mv(version,mv)
    paths = [analog.coefficients(data, ch, rising, level_mv=level if ch==i else 0,
                                 version=version, range_mv=mv, band=band,
                                 width_mv=width if ch==i else 0) for ch in range(2)]
    bias = [p[0] for p in paths]
    pair = lambda x,y: x | (y << 16)
    rev = returns(data, i, rising, *bias[i][1:], mv, band, pilot=pilot)
    arm = 45 + 2*sum((bias[n][0]!=32768)+bool(caps[n]) for n in range(2))
    ratio_and_level = 1 | ((level & 255)<<8) if version>=254 else 1
    require(a[3] == pair(*paths[i][1]) and b[3] == pair(*caps)
            and [a[14],b[14]] == [pair(down,up) for _,up,down in bias]
            and (a[15],b[15]) == (pair(*rev[:2]),pair(rev[2],ratio_and_level)), 'comparator and offset codes')
    require((a[4],b[4],a[5]) == (writes+7*moves,commands+3*moves,delay+30000*moves) and a[12] == arm
            and a[5]+8000 <= b[5] <= 1000000+180000*extra and 4+2*b[4] <= a[6] <= 3072
            and a[4] <= b[6] <= 1872, 'front end transactions')
    require((a[7],b[7]) == (0x7fff,0xc03) and points <= a[8] <= points+127
            and (a[11],b[8]) in ((3,0x428),(5,0x420)) and b[11] == 1
            and (a[9],b[9],a[10]) == (0x3c076 if resumed else 2,0x3c076,0x46) and b[10] in (0,0x6000f)
            and b[12] == count+2 and a[13] == points and 518000+152000*extra <= b[13] < min(645000+180000*extra,b[5]), 'arm and release')
    fields = dict(InputStimulus=1, InputReady=1, InputPhase=4, InputFailure=0, InputReadFailure=0,
                  InputControl=0, InputStage=10, InputKey=choice, InputRangeMV=mv, InputTarget=count,
                  InputRecords=count, InputPolls=a[8], InputObservedUS=b[13], InputEventBytes=40*count,
                  InputMaster=1, InputRestored=1, InputRetained=0, InputPages=53*count, InputFrames=689*count,
                  InputTransfers=transfers)
    return dict(card=name, registryID=rid, tableSHA256=sha256(data).hexdigest(), words=v,
                fields=fields), [p[0] for p in bias]


def validate_metadata(src, summary, data, front, *, single=False, paired_steps=False, joint_previous=0):
    table = src['table']
    name, rid, version = table['card'], table['registryID'], table['version']
    v = src['receipt']
    require(not joint_previous or (version>=276 and paired_steps),'unexpected previous group')
    proof, center = decode(v[:16], data, name, rid, version, summary['physicalReads'],
                           resumed=bool(joint_previous), paired=paired_steps)
    preset = analog.unpack_preset(v[2]>>32, version)
    wide = (paired_steps and version >= 295 and preset == (1000,300) and
            proof['fields']['InputRecords'] == 4 and proof['fields']['InputKey'] == 34 and
            src['words'][-1] and src['words'][12] == v[2]>>32)
    require((front.get('rangeMV'),front.get('filterMHz')) == preset and
            'rangesMV' not in front and 'filtersMHz' not in front and
            ((single and not paired_steps) or preset == (1000,20) or wide), 'inconsistent comparator front end')
    a, b = [x&MASK for x in v], [x>>32 for x in v]
    count = proof['fields']['InputRecords']
    if paired_steps:
        require(not single and name == 'A' and (count == 4 or (version >= 264 and count in (8, 16))) and (version >= 256 or proof['fields']['InputKey'] == 33),
                'expected shared step sender')
    points, base = 6*count-2, 20+12*count
    require(len(v)==base+38+5*count, 'comparator descriptor size')
    require([a[16],b[16]] == center and (a[17],b[17]) == (65535,65535) and
            (a[18],b[18],v[19],v[20]) == (0x10df,0x11df,0x10df,0) and
            4+2*b[4] <= a[21] <= a[6] and (b[21],a[22],b[22],a[23],b[23]) == (4,count,count,10,15),
            'sources, clock or record count')
    master, events = event_payload(v[base:], records=count, burst_us=b[13],joint_previous=joint_previous,
                                   local_steps=(single and version>=240) or (paired_steps and version>=243))
    require(1 <= master < 50000 and master <= v[-2]-v[-3] <= a[base+3] <= b[5], 'event master window')
    high, low = struct.unpack_from('<II',data,8040)
    require(60 <= low < high <= 200, 'TDC bounds')
    positions = []
    ticks = []
    for n in range(count):
        start, ref, stop, fine, sync = (events[k][n] for k in (2,3,4,5,7))
        span = ref-start
        require(0 < start < ref == sync and 160000 <= span <= 16*(SLOT//2)//64 and
                170001 <= stop-span <= 170009 and
                ((fine>>12)-ref == -19 or 0 <= (fine>>12)-ref < 128), 'TDC and circular counts')
        if n:
            previous = events[3][n-1]
            require(start >= previous+170001 and ref >= previous+15000000, 'overlapping steps')
        first = (16*span+((fine>>8)&15)-int((fine&255)>low))//2-PRE
        require(first >= 0, 'pretrigger')
        ticks.append(span)
        positions.append((first*8,stop*64))
    require(events[3][-1]-events[2][0]+170001 <= b[13]*200+512, 'trigger span')
    last_us, last_done, last_cursor = 0,0,0
    for n in range(points):
        k = 24+2*n
        us, cursor = a[k],b[k]
        done = 0 if n<3 else 1+(n-3)//6
        gap = 0 if n==0 else 2000 if n==1 or n%6==4 else 30000
        require(a[k+1] == ((done<<16)|(10 if n==points-1 else 5)) and b[k+1] == 0xc03
                and last_us+gap <= us < 645000+180000*(count-4), 'unstable checkpoint')
        if n==points-1:
            require(cursor == 0 and us == b[13], 'last checkpoint')
        else:
            require(64 <= cursor < 16*(SLOT//2) and cursor%8 == 0 and cursor <= ticks[done]*64
                    and (done != last_done or cursor > last_cursor), 'stale or overrun cursor')
        last_us, last_done, last_cursor = us,done,cursor
    return proof, events, positions


def read_file(file, *, session=None, retain=None, context=None):
    src, summary, table, name, rid, version, data, ids, front, v = centered_header(file, MAGIC)
    proof, events, positions = validate_metadata(src, summary, data, front, single=True)
    if session is not None:
        p, card, saved = session
        require(p.version==version and name==card and identical(proof,saved), 'burst result')
        for k,suffix in [('table','calibration'),('trim','adc-trim'),('front','front')]:
            require(identical(src[k],p.read(name+'-'+suffix)), 'wrong '+k)
    step, selector = divmod(proof['fields']['InputKey']-1, 4)
    channel, rising = selector & 1, selector < 2
    sections = [] if retain is not None else None
    result = read_pages(file, summary, v[0], int(rid,16), positions, channel, rising,
                        proof['fields']['InputKey'], (0,0,0), retain=sections)
    require(not file.read(1), 'trailing data')
    if retain is not None:
        retain.extend(sections)
    if context is not None:
        context.update(pre=PRE,data=data,front=front,tableHash=table['sha256'],first=[p[0]//8 for p in positions],
                       name=name,rid=rid,version=version,origin=src['source'])
    return dict(receipt=proof, bindings=ids, summary=result, referenceTicks=events[3],
                internalStimulus=True, comparatorInput=channel, rising=rising, levelMV=(step-8)*5,
                sharedTrigger=False, timebaseVerified=False, physicalChannelsVerified=False, calibrated=False)


def collect_capture(base, target, token, session, expected):
    """Only import one complete ScopeDesk result. No device or live client access."""
    p,name,report=session
    uid=UUID(token)
    require(name in ('A','B') and uid.version==4 and str(uid).upper()==token,'desktop folder')
    folder=base/token
    require(folder.is_dir() and folder.resolve(strict=True)==folder and not target.exists() and
            not target.is_symlink(),'missing folder or existing import')
    for field,want in [('calibration',p.read(name+'-calibration')),('adc-trim',p.read(name+'-adc-trim')),
                       ('front',p.read(name+'-front')),('burst',report)]:
        q=folder/(name+'-'+field+'.json')
        require(q.is_file() and not q.is_symlink() and 0<q.stat().st_size<1024*1024 and
                identical(json.loads(q.read_bytes()),want),'ScopeDesk '+field)
    source=folder/(name+'.pxburst')
    depth=report['fields']['InputRecords']
    require(depth==4 or (p.version>=239 and depth in (8,16)),'import record count')
    size=HEADER+53*depth*PAGE
    require(source.is_file() and not source.is_symlink() and source.stat().st_size==size,
            'ScopeDesk comparator test')
    with source.open('rb') as f:
        payload=f.read(size+1)
    capture=read_file(BytesIO(payload),session=session)
    require(identical(capture['summary'],expected),'ScopeDesk summary')
    with target.open('xb') as f:
        os.fchmod(f.fileno(),0o600)
        require(f.write(payload)==len(payload),'short copy')
    # The ordinary verifier re-opens this copy and checks the whole recording again.


def verify_232_stop(p, result):
    """Validate the one failed receipt. No event tags can be inferred from its bitmask."""
    require(p.version == 232, 'wrong comparator stop version')
    empty = p.path('A-burst-desk')
    require(empty.is_file() and not empty.is_symlink() and empty.stat().st_size == 0,
            'unexpected v232 waveform response')
    absent = ('A-burst-cache', 'A-burst-verified', 'B-burst-desk', 'B-burst-cache',
              'B-burst-verified', 'B-driver-stop', 'burst-b', 'host-burst-b', 'desk-burst',
              'A-recheck-both', 'B-recheck-both', 'both', 'host-both', 'preflight', 'live', 'host-live')
    require(not any(os.path.lexists(p.path(key)) for key in absent)
            and not any(os.path.lexists(p.path(n, '.pxburst')) for n in 'AB'),
            'activity after comparator stop')
    for old in p.last.values():
        require(old.get('AnalogReady') == old.get('TrimReady') == 1 and old.get('Recheck') == 2 and
                old.get('AnalogRangeMV') == 1000 and old.get('AnalogBandwidthMHz') == 20 and
                old.get('PCICommand') == 0 and
                not any(k.startswith(('Input','Sense','Fast','Manual','Joint','Ring','Stream')) for k in old),
                'v232 predecessor')
    current = p.read('burst-a')['cards'][0]['probe']
    delta = {k: v for k, v in current.items() if k not in p.last['A']}
    require(len(delta) == 70 and all(k.startswith('Input') and type(v) is int for k, v in delta.items()) and
            sha256(json.dumps(delta, sort_keys=True, separators=(',', ':')).encode()).hexdigest() ==
            'e9ef1cdbf0d526cbf545d1b2bf1b4865e29ab643dfc6a6a572313d4ab6e70104',
            'changed v232 counters')
    expected = dict(Key=66, Target=4, Stimulus=1, Failure=3, Phase=6, Control=17, Stage=10,
                    Checkpoints=22, State=10, Records=4, EndCount=4, Pulses=0, OutputChecks=6,
                    Issue=19, IndexIssue=4, IssueIndex=6, PlanIssue=0, Master=1, EventError=0,
                    EventBytes=160, Tags=0xbc, Words=20, Credit=8, MasterUS=1215, Final=1,
                    ClockReturned=1, FrontReturned=1, Ready=0, Pages=0, Frames=0, Transfers=0,
                    ReadFailure=0, Retained=0, Restored=0)
    require(all(delta['Input'+k] == v for k,v in expected.items()), 'unrecognized comparator stop')
    path = p.path('A-driver-stop')
    require(path.is_file() and not path.is_symlink() and path.stat().st_size == 1688 and
            sha256(path.read_bytes()).hexdigest() ==
            'd023af73ad6e65077e191089460eec4430a4e42ea9beef09e809c47eb583a323', 'different ScopeDesk stop')
    doc = p.read('A-driver-stop')
    r = doc['rejected']
    require(doc['format']=='SD200DriverStop1' and doc['sessionID']=='D5E4A6BD-C221-4124-9DB0-FF0D8CFD923D'
            and r['card']=='A' and r['identity']==p.ids[0] and r['kind']=='comparator' and r['version']==232
            and len(r['counters'])==52 and all(current.get(k)==v for k,v in r['counters'].items()),
            'ScopeDesk and driver stop disagree')
    p.last['A'] = dict(p.last['A'], **delta)
    p.snapshot('burst-a', aligned=True)
    result['independentSnapshots'] += 1
    result.update(stoppedAt='burst-a', burstStop=delta, stopReport=doc, analogTestBusMaster=True,
                  analogWaveformDMA=False, hostReceiptVerified=False, internalStimulus=True,
                  analogTriggerVerified=False, eventOrderVerified=False, eventWordsPublished=False)
    return result


def verify_185_stop(p, result):
    """A completed its event transfer, but rejected the run before any waveform read."""
    empty = p.path('A-burst-desk')
    require(p.version == 185 and empty.is_file() and not empty.is_symlink()
            and empty.stat().st_size == 0, 'unexpected v185 response')
    absent = ('A-burst-cache', 'A-burst-verified', 'B-burst-desk', 'B-burst-cache',
              'B-burst-verified', 'burst-b', 'host-burst-b', 'desk-burst', 'A-recheck-both',
              'B-recheck-both', 'both', 'host-both', 'preflight', 'live', 'host-live')
    require(not any(os.path.lexists(p.path(k)) for k in absent)
            and not any(os.path.lexists(p.path(n, '.pxburst')) for n in 'AB'), 'activity after v185 stop')
    previous = p.last['A']
    current = p.read('burst-a')['cards'][0]['probe']
    require(previous.get('AnalogReady') == previous.get('TrimReady') == 1
            and previous.get('Recheck') == 2 and previous.get('AnalogRangeMV') == 1000
            and previous.get('AnalogBandwidthMHz') == 20 and previous.get('PCICommand') == 0
            and not any(k.startswith(('Input','Sense','Fast','Manual','Joint','Ring','Stream')) for k in previous)
            and all(current.get(k) == v for k, v in previous.items()), 'changed v185 predecessor')
    delta = {k: v for k, v in current.items() if k not in previous}
    digest = sha256(json.dumps(delta, sort_keys=True, separators=(',', ':')).encode()).hexdigest()
    require(digest == 'ad306b45f597cfdee708478611ae2f3778cb99e5aa6690df3da9e76fbb9422aa'
            and delta['InputRecords'] == 4 and delta['InputControl'] == 17 and delta['InputStage'] == 10
            and delta['InputMaster'] == 1 and delta['InputEventBytes'] == 160
            and all(delta['Input' + k] == 0 for k in ('Ready','Frames','Pages','Transfers','Restored','Retained')),
            'different v185 stop')
    p.last['A'] = dict(previous, **delta)
    p.snapshot('burst-a', aligned=True)
    result['independentSnapshots'] += 1
    result.update(stoppedAt='burst-a', burstStop=delta, analogTestBusMaster=True, analogWaveformDMA=False,
                  hostReceiptVerified=False, internalStimulus=True, analogTriggerVerified=False)
    return result


def verify_binding(root, version, through='live', *, collect=False):
    require(type(version) is int and 185 <= version <= analog.SUPPORTED_PRESET_VERSION, 'driver version')
    require(through in ('burst-a','burst-b','live') and (not collect or through!='live'), 'capture phase')
    p = analog.NativePair(version, Path(root))
    result = analog.verify_binding(root,version,'front-b',pair=p)
    result['frontResponses'] = analog.verify_desk_front(p,result)
    result['bursts'] = {}
    if version == 232:
        require(not collect and through in ('live','burst-a'), 'v232 stopped before publishing a waveform')
        return verify_232_stop(p, result)
    if version == 185:
        require(not collect and through == 'live', 'v185 stopped before publishing a waveform')
        return verify_185_stop(p, result)
    seen, tokens, bindings = [],set(),None
    for i,name in enumerate('AB'):
        phase = 'burst-'+name.lower()
        old = p.last[name].copy()
        require(old.get('TrimReady')==1 and old.get('Recheck')==2 and
                'AnalogSweep' not in old and
                not any(k.startswith(('Input','Sense','Fast','Manual','Joint','Ring','Stream')) for k in old),
                'unprepared comparator test')
        entry = p.read(name+'-burst-desk')
        token = entry['sessionID']
        uid = UUID(token)
        require(set(entry)=={'sessionID','result'} and uid.version==4 and
                str(uid).upper()==token and token not in tokens,'desktop session')
        tokens.add(token)
        raw = entry['result']
        require(set(raw)=={'recording','report'},'unexpected desktop result')
        proof, wave = raw['report'],raw['recording']
        data = analog.validate(p.read(name+'-calibration'),name,p.ids[i],version)
        checked,_ = decode(proof['words'],data,name,p.ids[i],version,wave['physicalReads'])
        require(analog.unpack_preset(proof['words'][2]>>32,version) ==
                (old.get('AnalogRangeMV'),old.get('AnalogBandwidthMHz')), 'front changed before arm')
        require(identical(proof,checked) and identical(proof,p.read(name+'-burst-cache')),'committed evidence')
        p.snapshot(phase,changed=name,aligned=True)
        require(identical(p.last[name],dict(old,**proof['fields'])),'registry transition')
        path = Path(root)/f'v{version}-{name}.pxburst'
        if collect and through==phase:
            base=Path.home()/'Library/Application Support/ScopeDesk/SD200'
            collect_capture(base,path,token,(p,name,proof),wave)
        require(path.is_file() and not path.is_symlink() and SIZES.get(path.stat().st_size)==checked['fields']['InputTarget'],'comparator waveform')
        with path.open('rb') as stream:
            capture = read_file(stream,session=(p,name,proof))
        require(identical(wave,capture['summary']) and bindings in (None,capture['bindings']),'binding or body changed')
        bindings = capture['bindings']
        result['bursts'][name] = dict(sessionID=token,referenceTicks=capture['referenceTicks'],**raw)
        result['independentSnapshots'] += 1
        seen.append(proof)
        if through==phase:
            return result
    before = p.read('desk-front').copy()
    before['burstChecks'] = seen
    require(identical(before,p.read('desk-burst')),'desktop result changed')
    result.update(analogTestBusMaster=True,analogWaveformDMA=True,analogTrigger=True,
                  internalStimulus=True,sharedTrigger=False)
    return analog.final_checks(p,result)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('source', type=Path)
    parser.add_argument('--version',type=int)
    parser.add_argument('--through',choices=('burst-a','burst-b','live'),default='live')
    parser.add_argument('--collect',action='store_true',help='import one validated ScopeDesk file to a fresh path')
    args = parser.parse_args()
    path = args.source
    if args.version is not None:
        report = verify_binding(path,args.version,args.through,collect=args.collect)
    else:
        require(not args.collect and args.through=='live', 'phase requires a binding')
        require(path.is_file() and not path.is_symlink() and path.stat().st_size in SIZES, 'burst recording length')
        with path.open('rb') as handle:
            report = read_file(handle)
    print(json.dumps(report, indent=2))


if __name__ == '__main__':
    main()
