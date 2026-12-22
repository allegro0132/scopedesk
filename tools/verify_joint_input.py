"""Independent SD200J02/J04/J07/J08 fixed input reader. No PCI, DriverKit, or NI runtime access."""
import argparse
import io
import os
from uuid import UUID
from hashlib import sha256
import json
from pathlib import Path
import struct

if __package__:
    from . import verify_paired as pair_file
    from .verify_input import decode, fixed_route, holdoff
    from .verify_analog import SUPPORTED_PRESET_VERSION
else:
    import verify_paired as pair_file
    from verify_input import decode, fixed_route, holdoff
    from verify_analog import SUPPORTED_PRESET_VERSION

require = pair_file.require
pair = pair_file.pair
SLOT, PRE = pair_file.SLOT, pair_file.PRE
CAPTURE, EXPIRY = 0x5160f108, 0x5160f109
# pre- and post-reference groups followed by the two hardware counts.
GEOMETRY = ((1280000,1359936,160000,170001),
            (659984,1979952,82498,247503),
            (1319968,1319968,164996,165005),
            (1979952,659984,247494,82507))
MASK = (1 << 32) - 1


def listener(y, done, geometry, version, slots=2, limit=40000, bound=2*SLOT):
    pre, _, lead, trail = geometry
    # The first pre-trigger latch is read on B. Later captures have
    # events only. Derive the slot aperture from the negotiated count.
    span = 2*SLOT//slots
    end = 134+5*slots
    padding = end+2*slots-4
    require(not any(y[padding:]), 'B reserved words')
    lo = [n & MASK for n in y]
    hi = [n >> 32 for n in y]
    old, active, restored = hi[17], lo[19], hi[20]
    load = y[12] >> 26 if version >= 173 else 0
    expected = 0xc03 ^ load
    require(0 <= load <= 3 and (not load or lo[44] == lo[69] == expected),
            'listener load state changed')
    rearmed = (0x3c077, 0x3c076) if old == 2 else ()
    require(pair(y[16]) == (9, 1) and lo[17] == 0 and old in (0, 2, 0x4000) and y[18] == 0 and
            ((active == 0x10108 or active == old != 0x4000) and hi[19] in (0, 0x6000f)
             or active in rearmed and not hi[19]) and lo[20] == 0 and
            restored in (old, 0x4000, *rearmed) and y[21] == MASK << 32 and not y[22] and
            pair(y[23]) == (6, 3 if done else 1) and y[26:28] == [0, 0] and
            y[29:32] == [0, (1 << 64)-1, (1 << 64)-1], 'B route or stopped state')
    polls, idle, serial, config = lo[39], lo[52], hi[52], lo[53]
    require(0 < y[24] <= y[25] <= y[64] < y[66] <= y[67] <= y[77] <= y[78] <= y[28] and
            y[28]-y[24] == y[35] < 350000 and y[66]-y[25] < limit+60000 and
            y[78]-y[77] < 32000 and 1 <= y[79] <= 160 and
            64 <= y[65] < SLOT-4096 and y[65] % 8 == 0 and
            0 < lo[68] <= polls == hi[68] <= 220 and 3 <= idle <= 384 and
            serial >= 4 and config >= 4 and hi[53] & 3 == 2 and
            lo[34] == 102+polls+idle+serial+config <= 3072 and
            hi[34] == 52-int(done)+2*(polls+idle) <= 1872, 'B wait, handoff or I/O count')
    require(y[32] == 10 << 32 and pair(y[33]) == (0x7fff if done else 0x7d7f, 1) and
            not y[36] and lo[37] == hi[38] == hi[44] == 1 and y[41] == y[43] == y[11] and
            y[45] == 0xd3 and y[46] == 0xffff0000ffff and
            all(s & ~0x40000 == 0x402 for s in pair(y[47])) and
            lo[48] == hi[48] in (0, 4) and lo[49] == lo[50] in (0, 2) and hi[49] == 16 and
            hi[50] in (0xd3, 0x13) and pair(y[51]) == (0x8e0, 0x80000440) and
            pair(y[54]) == (2048, span) and y[55:57] == [1, 0xf004] and
            1 <= y[57] <= 4*slots, 'B acquisition state')
    if not done and version >= 180:
        require(y[67] <= y[62] <= y[63] <= y[77], 'B stop before count ticket')
    else:
        require(not any(y[62:64]), 'unexpected stop times')
    history = [v for code in y[58:62]+y[end:padding] for v in pair(code)]
    last = seen = visit = previous = 0
    require(not any(history[y[57]:]), 'B padded transitions')
    for i, code in enumerate(history[:y[57]]):
        tick, state = divmod(code, 256)
        require(state in (3, 5, 6, 10) and state != last and last != 10 and
                previous < tick <= polls and (i or (tick == 1 and state == hi[37])) and
                (visit or state in (3, 5)), 'B transition sequence')
        if state == 5 and not visit:
            visit = tick
        seen |= 1 << state
        previous, last = tick, state
    require(visit == lo[68] and last == lo[38] and seen == hi[39] and
            hi[69] == (4 if done else 3) and 1 <= lo[71] <= 512 and hi[71] & ~0x40000 == 0x402 and
            lo[72] <= 40 and not lo[72] % 8 and hi[72] == 2,
            'B wait point or flow control')
    if not done:
        require(not any(y[75:77]) and not seen & ~0x68 and
                all(0 < n <= 65535 and not n & 0x100 for n in (lo[44], lo[69])) and
                pair(y[70]) == (0x281, 0xc0) and 64 <= y[40] < bound and not y[40] % 8 and
                (not y[42] or y[40] <= y[42] < bound and not y[42] % 8) and not any(y[96:end]),
                'B expiry must have no events, transfers or active controller')
        return [], [], 0
    master, events = pair_file.event_payload(y[96:end], records=slots, routed=True, shared_us=y[67]-y[64],
                                            shared_limit=limit+60000, load_mask=load)
    require(last == 10 and previous == polls and not y[40] and not y[42] and
            lo[44] == lo[69] == expected and pair(y[70]) == (lo[112], lo[97]) and
            pair(y[71]) == (hi[117], lo[117]) and lo[72] == y[end-4] and
            y[78] <= y[75] <= y[end-2] <= y[76] <= y[28] and master <= y[76]-y[75] < 50000 and
            y[24] <= y[end-3] <= y[64], 'B DMA ordering')
    positions = []
    maximum = (limit+60000)*157+512 if limit!=40000 else 16*span//64
    for i in range(slots):
        start, ref, same, duration = (events[k][i] for k in (2, 3, 7, 4))
        dt = ref-start
        require(ref == same and lead <= dt <= maximum and trail <= duration-dt <= trail+8
                and (not i or start >= events[3][i-1]+trail), 'B reference geometry')
        positions.append(((8*dt-pre)*8, 64*duration))
    require(y[65] < positions[0][1] and y[65]-64 <= (events[3][0]-events[2][0])*64 and
            events[3][-1]-events[2][0]+trail <= (y[67]-y[25])*(157 if slots==16 or limit!=40000 else 200)+512, 'B event freshness')
    return positions, events[3], master


def sender(x, y, config, table, geometry, version, slots=2):
    pre, _, lead, trail = geometry
    lo = [n & MASK for n in x]
    hi = [n >> 32 for n in x]
    span = 2*SLOT//slots
    end = 134+5*slots
    require(config['fields'].get('InputTarget',2)==slots and not any(x[end:]),
            'shared input target or reserved words')
    count = config['records']
    limit = config['fields'].get('InputDeadlineUS',40000)
    polls = hi[40] & 0xffff
    require(count == x[11] == y[11] and x[13] == config['key'] and
            lo[34] == x[13] and hi[34] == x[12] and
            0 < x[16] <= x[53] <= x[17] <= x[18] <= x[50] <= x[51] <= x[19] <= x[52] <= x[20] and
            x[20] <= x[54] <= x[21] <= x[22] <= x[23] and x[18]-x[53] < 32000 and
            x[22]-x[54] < 32000 and x[23]-x[16] < 350000 and 0 < x[20]-x[19] < limit+10000 and
            all(1 <= p <= 160 for p in x[26:28]) and x[28] in (0, 0x2322) and
            x[29:32] == [0, 0x640148, 1], 'A shared route or handshake')
    require(fixed_route(lo[56], hi[56], version), 'A receiver status or active mux')
    require(64 <= x[48] < SLOT-4096 and not x[48] % 8 and 0 < x[49] <= polls and
            lo[38] <= x[51]-x[50] and hi[38] <= x[52]-x[50] < limit+10000 and
            lo[55] in (0, 2, 0x4000) and hi[55] in (2, 0x3c076) and
            pair(x[57]) == (0x10df, 0x11df) and
            polls <= lo[58] <= 3072 and lo[36] <= hi[58] <= 1872 and
            lo[59] in (3, 5) and hi[59] & 32 and (x[49] == 1) == (lo[59] == 5) and
            not any(x[64:96]), 'A waiting state or front end')
    require(not x[62] and pair(x[63]) == ((0x200148, 0x6000f) if version >= 192 else (0, 0)),
            'A mux baseline, restore or issued commands')
    if count < slots and version >= 180:
        require(x[52] <= y[66] and y[77] <= x[60] <= x[20] and x[21] <= y[78]
                and x[60]-x[52] < 8000 and x[60]-x[19] < limit+8000 and 1 <= x[61] <= 80,
                'A did not observe B stopped before TX release')
    else:
        require(not any(x[60:62]) and x[21] <= y[66], 'late or unexpected TX release')
    require(x[17] <= y[90] and y[64] <= x[18] and
            y[28] <= x[22] and x[23] <= y[92], 'unsafe trigger or DMA overlap')
    if count != slots:
        require(not any(x[24:26]) and hi[59] == hi[44] and not any(x[96:]),
                'A expiry must have no events or bus master')
        return [], [], 0
    master, events = pair_file.event_payload(x[96:end], records=slots, centered_us=config['waitUS'], centered_limit=limit, ordered=pre!=PRE,
                                             load_mask=config['key']>>26 if version>=172 else 0)
    require(x[23] <= x[24] <= x[end-2] <= x[25] <= y[92] and
            master <= x[25]-x[24] < 50000 and x[end-3] <= x[16] and y[76] <= x[24] and
            x[end-2]-x[end-3] <= hi[39] and x[55:60] == [x[k] for k in (45, 46, 47, 44, 41)],
            'A event DMA ordering or route')
    high, low = struct.unpack_from('<II', table, 8040)
    require(60 <= low < high <= 200, 'A phase table')
    positions = []
    maximum = limit*157+512 if limit!=40000 else 16*span//64
    for i in range(slots):
        start, ref, duration, fine, copy = (events[k][i] for k in (2, 3, 4, 5, 7))
        dt = ref-start
        require(ref == copy and lead <= dt <= maximum and trail <= duration-dt <= trail+8 and
                (not i or start >= events[3][i-1]+trail) and
                ((fine >> 12)-ref == -19 or 0 <= (fine >> 12)-ref < 128), 'A phase or position')
        first = (16*dt+((fine >> 8) & 15)-int((fine & 255) > low))//2-pre
        require(first >= 0, 'A insufficient pretrigger')
        positions.append((first*8, duration*64))
    require(x[48] < positions[0][1] and x[48]-64 <= (events[3][0]-events[2][0])*64 and
            events[3][-1]-events[2][0]+trail <= config['waitUS']*(157 if slots==16 or limit!=40000 else 200)+512, 'A event freshness')
    return positions, events[3], master


def validate(source, summaries=None, fixture=False):
    done = summaries is not None
    require(type(fixture) is bool and type(source) is dict and
            set(source) == ({'a', 'b', 'source'} if fixture else {'a', 'b', 'source', 'bindings'}) and
            source['source'] == ('fixture' if fixture else 'directDMA'), 'source identity')
    if not fixture:
        ids = source['bindings']
        require(type(ids) is list and len(ids) == 2 and all(type(s) is str and
                len(s) <= 18 and 0 < int(s, 16) < 1 << 64 and hex(int(s, 16)) == s for s in ids)
                and ids[0] != ids[1], 'service bindings')
    # The outer magic and each card's independent length and marker
    # have to agree. No success key can be relabelled as an expiry.
    require(type(source['a']) is dict and type(source['a'].get('words')) is list, 'missing sender receipt')
    length = len(source['a']['words'])
    slots = next((n for n,g in pair_file.FIXED_GEOMETRY.items() if g[0]==length),None)
    require(slots is not None, 'fixed-input header length')
    _,minimum,marker,max_hold = pair_file.FIXED_GEOMETRY[slots]
    base = marker+int(not done)
    if done:
        require(type(summaries) is list and len(summaries) == 2 and
                all(type(s) is dict and 689*slots <= s['physicalReads'] <= 692*slots for s in summaries),
                'both DMA summaries required')
    raw, fronts, ports = [], [], []
    for i, name in enumerate('AB'):
        c = source[name.lower()]
        require(type(c) is dict and set(c) == {'table', 'front', 'trim', 'words'}, 'card fields')
        w, table = c['words'], c['table']
        rid, version = table['registryID'], table['version']
        require(type(version) is int and 143 <= version <= SUPPORTED_PRESET_VERSION and type(w) is list and
                len(w) == length and version>=minimum and all(type(x) is int and 0 <= x < 1 << 64 for x in w), name+' receipt')
        code=((w[0]>>40)&15)-(4 if slots>2 else 1)
        require(code==0 or (version>=165 and 1<=code<=3), 'joint origin or API')
        pre,post,lead,trail=GEOMETRY[code]
        delay=holdoff(w[0],version,allow=version>=178)
        interval=(w[0]>>48)&15
        window=(w[0]>>57)&3
        require(not window or (window in (1,2) and version>=272), 'shared waiting window or API')
        limit=(40000,100000,200000)[window]
        bound=(2,5,9)[window]*SLOT
        require((window or interval<=max_hold) and (slots-1)*delay+lead+trail<limit*625//4,
                'holdoff does not fit this input count')
        word = (window<<57) | ((base+(code<<8)+(interval<<16)) << 32) | (0x51600000+version-5)
        require(w[0] == word and w[1] and hex(w[1]) == rid and
                w[2:11] == [i+2, length, 2*SLOT//slots, lead, trail, pre, post, 53*slots, 1] and
                w[11] in ((slots,) if done else range(slots)) and (w[13] == 0 if i else 0 < w[13] < 1 << 28) and
                not any(w[14:16]), name+' identity, count or geometry')
        data = pair_file.validate(table, name, rid, version)
        pair_file.verify_trim(c['trim'], data, name, rid, version)
        front, _ = pair_file.validate_report(c['front'], 'front-'+name.lower(), data, rid, version)
        high, low = struct.unpack_from('<II', data, 8040)
        packed = w[12]&65535 if i else w[12]
        paths = pair_file.unpack_sweep(packed, version)
        if paths[0]!=paths[1]:
            require(version>=153 and front.get('sweepKey')==packed and
                    paths==tuple(zip(front['rangesMV'],front['filtersMHz'])),name+' split preset')
        else:
            require(paths[0]==(front['rangeMV'],front['filterMHz']),name+' scalar preset')
        require(60 <= low < high <= 200,
                name+' TDC bounds or qualified preset')
        raw.append(data)
        ports.append(w)
        fronts.append(front)
    x, y = ports
    require(x[0] == y[0] and x[1] != y[1] and x[11] == y[11], 'swapped cards, versions or counts')
    first,second=pair_file.unpack_sweep(x[12],version)
    config = decode(x[32:48], raw[0], 'A', hex(x[1]), version,first[0],
                    summaries[0]['physicalReads'] if done else 0, band=first[1],
                    other=second if first!=second else None)
    require(config['fields'].get('InputOrigin',0)==code and config['fields'].get('InputHoldoffTicks',0)==delay
            and config['fields'].get('InputDeadlineUS',40000)==limit
            and 'InputArm' not in config['fields'], 'unexpected sender position, wait, holdoff or single-card repeat')
    b = pair_file.listener_front(x, y, raw[1], fronts[1], version, expired=not done)
    a_pos, a_refs, a_us = sender(x, y, config, raw[0], GEOMETRY[code], version, slots)
    b_pos, b_refs, b_us = listener(y, done, GEOMETRY[code], version, slots, limit, bound)
    report = dict(version=version, fixture=fixture, sharedTrigger=True, backplane='PXI_Trig0',
                  registryIDs=[hex(w[1]) for w in ports], frontPresets=[w[12]&65535 for w in ports],
                  triggerInput='A'+str(config['input']), rising=config['rising'], levelMV=config['levelMV'],
                  triggerChoice=config['key'], count=x[11], expired=not done, waitUS=config['waitUS'],
                  comparatorDAC=[config['lowDAC'], config['highDAC']], listenerFront=b,
                  tableSHA256=[sha256(t).hexdigest() for t in raw], calibrated=False,
                  physicalChannelsVerified=False, timebaseVerified=False, relativeDelayVerified=False,
                  eventBytes=[40*slots, 32*slots] if done else [0, 0], eventMasterUS=[a_us, b_us],
                  masterWindowsUS=[x[24:26], y[75:77]], transferOrder=['B', 'A'] if done else [],
                  waveformPages=106*slots if done else 0, fixedOffsets=True)
    if slots>2:
        report.update(target=slots,recordsPerCard=slots)
    if version >= 192:
        report.update(receiverStatus=x[56] & 0xffffffff, muxBefore=x[62] & 0xffffffff,
                      muxReadback=x[56] >> 32, muxAfter=x[62] >> 32,
                      rxCommand=x[63] & 0xffffffff, muxCommand=x[63] >> 32)
    if window:
        report.update(edgeWaitLimitUS=limit,edgePollIntervalUS=limit//80,listenerLimitUS=limit+60000)
    if delay:
        report.update(holdoffTicks=delay,holdoffUS=delay*4//625,holdoffSource='A')
    if code:
        report.update(pretriggerGroups=pre, posttriggerGroups=post, pretriggerPercent=code*25)
    if done:
        gaps = []
        for k in range(1, slots):
            for j in range(k):
                xgap,ygap = (refs[k]-refs[j] for refs in (a_refs,b_refs))
                require(xgap>=delay and ygap+1>=delay and abs(ygap-xgap)<=1, 'trigger separation or holdoff')
                gaps.append(dict(first=j+1,last=k+1,ticksA=xgap,ticksB=ygap))
        if slots>2:
            report.update(intervals=gaps)
        spacing = [refs[-1]-refs[0] for refs in (a_refs,b_refs)]
        delta = spacing[1]-spacing[0]
        report.update(referenceTicks=[a_refs, b_refs], spacingTicks=spacing, equalSpacing=all(g['ticksA']==g['ticksB'] for g in gaps),
                      intervalDeltaTicks=delta, firstGroups=[[p[0]//8 for p in pos] for pos in (a_pos, b_pos)])
    return report, (a_pos, b_pos), config, raw


def verify(file, fixture=False, *, retain=None, context=None):
    raw = file.read(pair_file.HEADER)
    target = pair_file.FIXED_FILES.get(raw[:8])
    require(target is not None, 'fixed input signature')
    doc = pair_file.header(raw, fixed=True, input_slots=target)
    src, summaries = doc['source'], doc['summaries']
    report, positions, config, tables = validate(src, summaries, fixture)
    require(target==report.get("target",2), "record type disagrees with target")
    sections = [] if retain is not None else None
    result = []
    for i, name in enumerate('ab'):
        w = src[name]['words']
        trigger = (2, True, 0) if i else (config['input'], config['rising'], config['key'])
        result.append(pair_file.read_pages(file, summaries[i], w[0], w[1], positions[i],
                                           *trigger, (0, 0, 0), retain=sections))
    require(not file.read(1), 'trailing bytes')
    report['summaries'] = result
    if retain is not None:
        retain.extend(sections)
    if context is not None:
        context.update(tables=tables, source=src, config=config)
    return report


def expiry(data, fixture=False):
    require(0 < len(data) <= 1048576, 'expiry length')
    source = json.loads(data)
    require(pair_file.canonical(source) == data, 'non-canonical expiry')
    return validate(source, fixture=fixture)[0]


def levels(report, context, retained):
    if __package__:
        from .verify_levels import slot_levels, virtual_bindings
    else:
        from verify_levels import slot_levels, virtual_bindings
    slots=report.get('target',2)
    require(len(retained) == 2*slots and not report['expired'], 'complete input records required')
    estimates = []
    for i, name in enumerate('AB'):
        table, src = context['tables'][i], context['source']
        first,second=pair_file.unpack_sweep(report['frontPresets'][i], report['version'])
        front = dict(rangeMV=first[0],filterMHz=first[1]) if first==second else dict(
            rangesMV=[first[0],second[0]],filtersMHz=[first[1],second[1]])
        values = retained[slots*i:slots*(i+1)]
        require(sha256(table).hexdigest() == report['tableSHA256'][i] and
                [sha256(s).hexdigest() for s in values] == report['summaries'][i]['dataSHA256'],
                'wrong card table or retained columns')
        info = dict(name=name, rid=report['registryIDs'][i], origin=src['source'], version=report['version'],
                    virtual=virtual_bindings(src),
                    data=table, tableHash=report['tableSHA256'][i], first=report['firstGroups'][i],pre=report.get('pretriggerGroups',PRE),
                    front=front)
        setting = dict(offsetDAC=report['listenerFront']['offsetDAC'],
                       listenerKey=report['listenerFront'].get('listenerKey',0)) if i else context['config']
        result, _ = slot_levels(info, setting, report['referenceTicks'][i], values, listener_count=slots if i else None)
        estimates.append(result)
    return estimates


def input_rows(source, config, summaries):
    """Reconstruct each final IORegistry row from a validated shared-input payload."""
    count=config['records']
    slots=config["fields"].get("InputTarget",2)
    require(slots in pair_file.FIXED_GEOMETRY, "shared input count")
    expect_pages=count==slots
    require(len(summaries)==(2 if expect_pages else 0),'wrong number of card summaries')
    result=[]
    for i,name in enumerate('ab'):
        w=source[name]['words']
        polls=w[39]&MASK if i else (w[40]>>32)&0xffff
        value=w[12]
        code=((w[0]>>40)&15)-(4 if slots>2 else 1)
        require(0<=code<4 and w[11]==count and 1<=polls<=(220 if i else 81),
                'trigger polls, origin or count')
        transfers=summaries[i]['physicalReads'] if expect_pages else 0
        row=pair_file.registry(i,transfers)
        row.update(JointPreset=value,JointChoice=0 if i else config['key'],
                   JointInput=1,JointInputCount=count,JointInputPolls=polls,
                   JointExpired=int(not expect_pages),JointMaster=int(expect_pages),
                   JointNoCreditReason=0 if expect_pages else 28)
        if slots>2:
            row.update(JointInputTarget=slots,JointPages=53*slots,JointFrames=689*slots,JointEventBytes=(32 if i else 40)*slots)
        if code:
            row['JointPretrigger']=GEOMETRY[code][0]
        if 'InputDeadlineUS' in config['fields']:
            row['JointDeadlineUS']=config['fields']['InputDeadlineUS']
        delay=config['fields'].get('InputHoldoffTicks',0)
        if delay:
            row['JointHoldoffTicks']=delay
        if not expect_pages:
            row.update(JointPages=0,JointFrames=0,JointEventBytes=0,JointTags=0,JointReady=0)
        result.append(row)
    return result


def receipt(entry):
    require(type(entry) is dict and set(entry)=={'sessionID','result'},'desktop receipt')
    token=entry['sessionID']
    require(type(token) is str and len(token)==36,'desktop session')
    session=UUID(token)
    require(session.version==4 and str(session).upper()==token,'invalid desktop session')
    answer=entry['result']
    require(type(answer) is dict and set(answer)=={'report','summaries'} and
            type(answer['report']) is dict and type(answer['summaries']) is list and
            len(answer['summaries']) in (0,2),'shared trigger receipt')
    return token,answer


def match_input(p, entry, info, source, config):
    """Bind both cards, calibration snapshots and the exact receipt to the same run."""
    token,answer=receipt(entry)
    bindings=p.log('prepared')['bindings']
    require(not info['fixture'] and source['source']=='directDMA' and
            info['version']==p.version and info['registryIDs']==p.ids and
            source['bindings']==[hex(bindings[k]) for k in 'AB'],'changed cards or service binding')
    expected=dict(report=config,summaries=info.get('summaries',[]))
    require(pair_file.canonical(answer)==pair_file.canonical(expected),'ScopeDesk report mismatch')
    for name in 'AB':
        card=source[name.lower()]
        for field,suffix in [('table','calibration'),('trim','adc-trim'),('front','front')]:
            require(pair_file.canonical(card[field])==pair_file.canonical(p.read(name+'-'+suffix)),
                    name+' cache mismatch')
        require(not any(k.startswith(('Joint','Fast','Edge','Input','Manual','Ring'))
                        for k in p.last[name]),'prior acquisition')
    rows=input_rows(source,config,answer['summaries'])
    for n,row in zip('AB',rows):
        p.last[n]=dict(p.last[n],**row)
    p.snapshot('joint-input',aligned=True)
    return token


def verify_host_stop(p, result):
    """A rejected host response cannot be reconstructed from registry counters."""
    require(p.version in (180, 188), 'wrong stop version')
    empty = p.path('AB-input-desk')
    require(empty.is_file() and not empty.is_symlink() and empty.stat().st_size == 0,
            'unexpected shared input receipt')
    absent = ('AB-expired', 'AB-input-verified', 'A-recheck-both', 'B-recheck-both',
              'both', 'host-both', 'preflight', 'live', 'host-live')
    require(not any(os.path.lexists(p.path(k)) for k in absent)
            and not os.path.lexists(p.path('AB', '.pxjoint')), 'activity after joint input stop')
    expected = ('24d113e046830ecea2f77c912ec74119d9389db74d01d6e6fe0c085cf9bc1646',
                '542b150bd94e1b2345eab97a833a79d7c24e7827ca5be758c377bc4b8454fb88')
    polls = (61, 63)
    if p.version == 188:
        expected = ('1add4baa34a7c75de86fe432ce5d4c102c8fd00433a2b45d010efa13d15e3944',
                    '28b8f7b1d3fca8a10cc710f8cd2d7614411563d8caf220b6837a3f63a05570c7')
        polls = (59, 62)
        path = p.path('AB-rejected')
        require(path.is_file() and not path.is_symlink() and 0 < path.stat().st_size <= 1048576,
                'missing v188 diagnosis')
        digest = sha256(path.read_bytes()).hexdigest()
        require(digest == 'ce971319b625238764428295dda72844b80a402ac7a3870533ac9fdea3a28cae',
                'changed v188 diagnosis')
        diag = p.read('AB-rejected')
        evidence = diag['evidence']
        x, y = [evidence[k]['words'] for k in 'ab']
        require(diag['accepted'] is False and diag['stage']=='decode' and
                diag['choice']==x[13] and diag['listener']==y[12] and diag['origin']==2 and
                all(len(w)==144 and w[11]==0 for w in (x,y)) and
                (x[40]>>32,y[39]&0xffffffff)==polls and x[56]==0x46, 'wrong rejection')
        result.update(rejectionSHA256=digest, rejectionStage=diag['stage'],
                      txEnabledUS=x[20]-x[19], stopReplyUS=x[60]-x[52],
                      activeInput=x[56]&0xffffffff, muxReadback=x[56]>>32)
    cards = p.read('joint-input')['cards']
    stop = {}
    for i, name in enumerate('AB'):
        before = p.last[name]
        probe = cards[i]['probe']
        require(before.get('AnalogReady') == before.get('TrimReady') == 1
                and before.get('AnalogRangeMV') == 1000 and before.get('AnalogBandwidthMHz') == 20
                and not any(k.startswith(('Joint', 'Fast', 'Input', 'Ring', 'Manual', 'Edge')) for k in before)
                and all(probe.get(k) == v for k, v in before.items()), 'changed joint predecessor')
        delta = {k: v for k, v in probe.items() if k not in before}
        digest = sha256(json.dumps(delta, sort_keys=True, separators=(',', ':')).encode()).hexdigest()
        require(digest == expected[i] and probe['PCICommand'] == 0 and delta['JointPhase'] == 4
                and delta['JointExpired'] == delta['JointRestored'] == 1
                and delta['JointPretrigger'] == 1319968 and delta['JointInputPolls'] == polls[i]
                and all(delta['Joint' + k] == 0 for k in (
                    'Master', 'EventBytes', 'Frames', 'Transfers', 'Pages', 'Ready', 'Retained',
                    'InputCount', 'Control', 'Failure', 'ReadFailure', 'EventFailure')), 'different joint stop')
        p.last[name] = dict(before, **delta)
        stop[name] = delta
    p.snapshot('joint-input', aligned=True)
    result['independentSnapshots'] += 1
    result.update(stoppedAt='joint-input', jointStop=stop, pretriggerPercent=50,
                  analogTestBusMaster=False, analogWaveformDMA=False, cleanExpiry=False,
                  hostReceiptVerified=False, driverReportedExpiry=True)
    return result


def verify_175_stop(p,result):
    """Both workers returned without credit. Never interpret this as a clean expiry."""
    require(p.version==175,'wrong stop version')
    empty=p.path('AB-input-desk')
    require(empty.is_file() and not empty.is_symlink() and empty.stat().st_size==0,
            'unexpected shared input receipt')
    absent=['AB-expired','AB-input-verified','A-recheck-both','B-recheck-both',
            'both','host-both','preflight','live','host-live']
    require(not any(os.path.lexists(p.path(k)) for k in absent)
            and not os.path.lexists(p.path('AB','.pxjoint')),'activity after v175 stop')
    expected=('01ca1d56a364cb0cdc881f7e0ba36dc1c7debf6ad2897b46c8f40b0edf883cbc',
              'dc00bec048346cadc23b56c7a9c16d3fddb3259252ab8476946e3319697ad2d1')
    previous=p.read('joint-input')['cards']
    observations={}
    for i,n in enumerate('AB'):
        old=p.last[n]
        probe=previous[i]['probe']
        require(old.get('AnalogReady')==old.get('TrimReady')==1 and old.get('AnalogRangeMV')==1000
                and not any(k.startswith(('Joint','Fast','Input','Ring','Manual','Edge')) for k in old)
                and all(probe.get(k)==val for k,val in old.items()),'changed v175 predecessor')
        delta={k:v for k,v in probe.items() if k not in old}
        digest=sha256(json.dumps(delta,sort_keys=True,separators=(',',':')).encode()).hexdigest()
        require(digest==expected[i] and probe['PCICommand']==0 and delta['JointControl']==(1,17)[i]
                and delta['JointFailure']==3 and delta['JointEventFailure']==28 and delta['JointState']==5+i
                and delta['JointPretrigger']==1319968 and delta['JointControlFlags']==0x7d7f
                and all(delta['Joint'+k]==0 for k in ('Master','EventBytes','Frames','Transfers','Pages',
                                                      'Ready','Restored','Retained','InputCount')),
                'different v175 stop')
        observations[n]=delta
        p.last[n]=dict(old,**delta)
    p.snapshot('joint-input',aligned=True)
    result['independentSnapshots']+=1
    result.update(stoppedAt='joint-input',jointStop=observations,pretriggerPercent=50,
                  analogTestBusMaster=False,analogWaveformDMA=False,cleanExpiry=False)
    return result


def verify_binding(root, version, *, final=True, collect=False):
    if __package__:
        from .collect_desk import read_record
        from .verify_calibration import NativePair, final_checks
        from .verify_analog import verify_binding as trials, verify_desk_front
    else:
        from collect_desk import read_record
        from verify_calibration import NativePair, final_checks
        from verify_analog import verify_binding as trials, verify_desk_front
    require(143<=version<=SUPPORTED_PRESET_VERSION and not (collect and final),'shared input version')
    p=NativePair(version,Path(root))
    result=trials(root,version,'front-b',pair=p)
    result['frontResponses']=verify_desk_front(p,result)
    if version==175 and final and not collect and not p.path('AB-input-desk').stat().st_size:
        return verify_175_stop(p,result)
    if version in (180, 188) and final and not collect and not p.path('AB-input-desk').stat().st_size:
        return verify_host_stop(p, result)
    entry=p.read('AB-input-desk')
    token,answer=receipt(entry)
    complete=bool(answer['summaries'])
    files=[p.path('AB-expired'),p.path('AB','.pxjoint')]
    path=files[int(complete)]
    other=files[int(not complete)]
    require(not os.path.lexists(other),'conflicting capture and expiry')
    if collect:
        require(not os.path.lexists(path),'refusing to replace a saved result')
        folder=Path.home()/'Library/Application Support/ScopeDesk/SD200'/token
        path=folder/('AB.pxjoint' if complete else 'AB-expired.json')
        require(not os.path.lexists(folder/('AB-expired.json' if complete else 'AB.pxjoint')),
                'conflicting desktop artifacts')
    target=answer['report'].get('fields',{}).get('InputTarget',2)
    require(type(target) is int and target in pair_file.FIXED_GEOMETRY, 'unsupported target')
    raw=read_record(path,complete,paired=complete,burst=target>2 and complete,steps=target if target>2 and complete else 4)
    if complete:
        context={}
        info=verify(io.BytesIO(raw),context=context)
        source,config=context['source'],context['config']
    else:
        source=json.loads(raw)
        require(pair_file.canonical(source)==raw,'non-canonical expiry')
        info,_,config,_=validate(source)
    match_input(p,entry,info,source,config)
    info['scopeDesk']=dict(sessionID=token,fileSHA256=sha256(raw).hexdigest(),bytes=len(raw),
                           transport='inProcess')
    result['independentSnapshots']+=1
    result.update(jointInput=info,analogTestBusMaster=complete,analogWaveformDMA=complete,
                  analogFullRate=complete)
    if collect:
        with files[int(complete)].open('xb') as out:
            os.fchmod(out.fileno(),0o600)
            out.write(raw)
    return final_checks(p,result) if final else result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('file', type=Path)
    parser.add_argument('--fixture', action='store_true', help='require a simulated pair')
    parser.add_argument('--levels', type=Path, help='compare with PXIeHost joint-levels output')
    parser.add_argument('--version', type=int, help='verify a signed desktop session under this directory')
    modes=parser.add_mutually_exclusive_group()
    modes.add_argument('--collect', action='store_true', help='verify then copy the local ScopeDesk result once')
    modes.add_argument('--through-joint', action='store_true', help='stop before final read-only rechecks')
    args = parser.parse_args()
    if args.version is not None:
        require(not args.fixture and not args.levels,'session mode requires the two real cards')
        report=verify_binding(args.file,args.version,collect=args.collect,final=not (args.through_joint or args.collect))
        print(json.dumps(report,sort_keys=True,indent=2,allow_nan=False))
        return
    require(not args.collect and not args.through_joint,'session version is required')
    path = args.file
    require(not path.is_symlink() and path.is_file(), 'regular file required')
    if path.suffix.lower() == '.pxjoint':
        require(path.stat().st_size in pair_file.PAIRED_SIZES, 'file length')
        context, retained = {}, [] if args.levels else None
        with path.open('rb') as f:
            report = verify(f, args.fixture, retain=retained, context=context)
        if args.levels:
            if __package__:
                from .verify_levels import same
            else:
                from verify_levels import same
            require(args.levels.is_file() and args.levels.stat().st_size <= 200000 and
                    same(json.loads(args.levels.read_bytes()), levels(report, context, retained)), 'levels mismatch')
            report.update(levelsMatched=True)
    else:
        require(path.suffix == '.json' and path.stat().st_size <= 1048576 and not args.levels, 'expiry evidence')
        report = expiry(path.read_bytes(), args.fixture)
    print(json.dumps(report, sort_keys=True, indent=2, allow_nan=False))


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, OverflowError, TypeError, KeyError, IndexError, struct.error, RecursionError) as err:
        raise SystemExit('invalid shared input: '+str(err)) from None
