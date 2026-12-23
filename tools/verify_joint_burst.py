"""Independent validation of a stepped PXI_Trig0 capture (SD200J03, SD200J05 or SD200J06).

A's references contain analog interpolation data. B sees routed digital
references only. Compare differences of counters, never their absolute epochs.
"""
from hashlib import sha256

if __package__:
    from .verify_burst import validate_metadata
    from .verify_edge_record import event_payload
    from .verify_calibration import validate, require
    from .verify_trim import verify as verify_trim
    from .verify_analog import validate_report, SUPPORTED_PRESET_VERSION
else:
    from verify_burst import validate_metadata
    from verify_edge_record import event_payload
    from verify_calibration import validate, require
    from verify_trim import verify as verify_trim
    from verify_analog import validate_report, SUPPORTED_PRESET_VERSION


MASK = (1 << 32)-1
SPAN = 1 << 27
FORMATS = {4: (0x5160b404, 160), 8: (0x5160b408, 228), 16: (0x5160b420, 364)}


def intervals(refs):
    rows = []
    require(len(refs) == 2 and len(refs[0]) == len(refs[1]) in FORMATS, 'paired reference counts')
    for end in range(1, len(refs[0])):
        for first in range(end):
            a, b = [ticks[end]-ticks[first] for ticks in refs]
            require(min(a, b) >= (end-first)*15000000 and abs(b-a) <= 1, 'unequal intervals')
            rows.append(dict(first=first+1, last=end+1, ticksA=a, ticksB=b))
    return rows


def receiver(y, count=4, *, previous=0):
    require(count in FORMATS and len(y) == FORMATS[count][1], 'receiver size')
    finish = 64+2*count
    meta = finish+24
    at_poll = meta+38+5*count
    extra = 180000*(count-4)
    require(not any(y[at_poll+count:-2]), 'listener reserved words')
    low, high = [n & MASK for n in y], [n >> 32 for n in y]
    before, active, after = high[17], low[19], high[20]

    def status(value):
        return before == 2 and value in (0x3c076, 0x3c077)

    enabled = (active == 0x10108 or active == before != 0x4000) and high[19] in (0, 0x6000f)
    prior = previous if low[0] >= 0x5160010f else 0
    route = (before == after == 0x3c076 and active in (0x3c076, 0x3c077) and not high[19]) if prior else (
        before in (0, 2, 0x4000) and (enabled or status(active) and not high[19])
        and (after in (before, 0x4000) or status(after)))
    require(y[16] == 1 << 32 | 9 and low[17] == 0 and not y[18] and route and low[20] == 0
            and y[21:24] == [MASK << 32, 0, 3 << 32 | 6]
            and not any(y[26:28]) and not y[29] and y[30:32] == [(1 << 64)-1]*2, 'listener route')
    polls, idle, serial, config, waiting = low[39], low[52], high[52], low[53], y[-2]
    require(count <= waiting < polls <= 384 and 3 <= idle <= 384
            and serial >= 4 and config >= 4 and high[53] & 3 == 2
            and low[34] == 97+polls+idle+serial+config+4*waiting <= 3072
            and high[34] == 50+2*(polls+idle)+waiting <= 1872, 'listener polling budget')
    require(y[32:34] == [10 << 32, 1 << 32 | 0x7fff] and not y[36] and low[37] == 1
            and y[38] == 1 << 32 | 10 and y[40:47] == [0, count, 0, count, 1 << 32 | 0xc03, 0xd3, 0xffff0000ffff]
            and low[47] & ~0x40000 == high[47] & ~0x40000 == 0x402
            and low[48] == high[48] in (0, 4) and low[49] == low[50] in (0, 2)
            and high[49] == 16 and high[50] in (0xd3, 0x13) and y[51] == 0x80000440000008e0
            and y[54:57] == [((1 << 29)//count) << 32 | 2048, 1, 0xf004] and 2 <= y[57] <= 8
            and not y[62] and (not y[63] or prior and y[63]==4), 'listener controller')
    history = []
    mask = state = at = first = 0
    changes = [v for i in range(58, 62) for v in (low[i], high[i])]
    for i, code in enumerate(changes[:y[57]]):
        poll, mode = divmod(code, 256)
        require(mode in (3, 5, 6, 10) and state != mode and state != 10 and at < poll <= polls
                and (i or (mode, poll) == (high[37], 1)) and (first or mode in (3, 5)),
                'listener history')
        if not first and mode == 5:
            first = poll
        history.append((poll, mode))
        at, state, mask = poll, mode, mask | (1 << mode)
    require(not any(changes[y[57]:]) and 0 < first == y[at_poll] and high[39] & 0x420 == 0x420
            and not high[39] & ~0x468 and mask & high[39] == mask and
            (at == polls and mask == high[39] if state == 10 else y[57] == 8 and at < polls),
            'listener masks or truncation')
    require(0 < y[24] <= y[25] <= y[64] < y[finish-2] < y[finish] <= y[finish+1] <= y[finish+5]
            <= y[finish+6] <= y[finish+3] < y[finish+4] <= y[28] and y[28]-y[24] == y[35] < 850000+extra
            and y[finish]-y[25] < 677000+extra and y[finish+6]-y[finish+1] < 110000 and 1 <= y[finish+7] <= 550
            and y[finish+4]-y[finish+3] < 50000 and y[finish+2] == count, 'listener acquisition or handoff time')
    master, events = event_payload(y[meta:at_poll], routed=True, records=count, shared_burst=True, joint_previous=prior)
    require(y[24] <= y[at_poll-3] <= y[25] and y[finish+3] <= y[at_poll-2] <= y[finish+4]
            and 0 < master <= y[finish+4]-y[finish+3] and y[at_poll-2]-y[at_poll-3] <= low[meta+3] <= y[35], 'listener event DMA')
    positions = []
    for i, ordinal in enumerate(y[at_poll:at_poll+count]):
        prev = next((s for p, s in reversed(history) if p <= ordinal), None)
        require(0 < ordinal < polls and (not i or ordinal > y[at_poll-1+i] and y[64+2*i] > y[62+2*i])
                and (prev == 5 or state != 10 and ordinal > at), 'missing per-record wait')
        start, ref, stop, sync = [events[k][i] for k in (2, 3, 4, 7)]
        cursor, dt = y[65+2*i], ref-start
        require(0 < start < ref == sync and 160000 <= dt <= 16*SPAN//64
                and 170001 <= stop-dt <= 170009 and (not i or start >= events[3][i-1]+170001)
                and 64 <= cursor < 16*SPAN and not cursor % 8 and cursor <= dt*64, 'listener circular counts')
        positions.append(((8*dt-1280000)*8, stop*64))
    require(not previous or previous < events[2][0], 'stale B reference')
    require(events[3][-1]-events[2][0]+170001 <= (y[finish]-y[25])*200+512, 'listener span')
    return positions, events[3], master


def validate_header(doc, fixture, listener_front, count=4):
    require(type(count) is int and count in FORMATS, 'stepped records')
    marker, words = FORMATS[count]
    finish = 64+2*count
    at_poll = finish+62+5*count
    extra = 180000*(count-4)
    src = doc['source']
    keys = {'a', 'b', 'source'}
    require(type(src) is dict and set(src) == (keys if fixture else keys | {'bindings'})
            and src['source'] == ('fixture' if fixture else 'directDMA'), 'paired step origin')
    if not fixture:
        bindings = src['bindings']
        require(type(bindings) is list and len(bindings) == 2 and all(
                type(b) is str and len(b) <= 18 and 0 < int(b, 16) < 1 << 64 and b == hex(int(b, 16))
                for b in bindings) and bindings[0] != bindings[1], 'driver binding tokens')
    raw, ids, fronts = [], [], []
    for i, name in enumerate('AB'):
        card = src[name.lower()]
        require(type(card) is dict and set(card) == {'front', 'table', 'trim', 'words'}, 'paired fields')
        table, w = card['table'], card['words']
        rid, version = table['registryID'], table['version']
        require(type(version) is int and 200 <= version <= SUPPORTED_PRESET_VERSION and
                (count == 4 or version >= 264) and type(w) is list and len(w) == words and all(type(n) is int and 0 <= n < 1 << 64 for n in w),
                name+' bootstrap')
        tag = (marker << 32) | (0x51600000 + version - 5)
        require(hex(w[1]) == rid and w[1] and w[:14] == [tag, w[1], 2+i, words, (1 << 29)//count, 160000, 170001,
                1280000, 1359936, 53*count, 1, count, w[12], 0 if i else w[13]], name+' fixed data path')
        data = validate(table, name, rid, version)
        verify_trim(card['trim'], data, name, rid, version)
        front, _ = validate_report(card['front'], 'front-'+name.lower(), data, rid, version)
        wide = version >= 295 and count == 4 and w[-1] and w[12] == 0x83e8
        require((w[12] == 1000 or wide) and 'rangesMV' not in front and 'filtersMHz' not in front and
                (front.get('rangeMV'), front.get('filterMHz')) == (1000, 300 if wide else 20),
                name+' common front')
        raw.append(data)
        ids.append(w[1])
        fronts.append(front)
    x, y = src['a']['words'], src['b']['words']
    pulse = x[30] >> 32 == 0x50464931
    require(ids[0] != ids[1] and x[0] == y[0] and y[14:16] == [0, 0x50464931 if pulse else 0],
            'card roles or pulse flags')
    gates = []
    if pulse:
        require(version >= 304 and count == 4 and x[-1] and x[12:14] == [0x83e8, 34], 'pulse front or trigger')
        for j, word in enumerate(x[26:30]):
            start = (x[60+12*j] & MASK) + ((word >> 32) & 65535)
            duration = word >> 48
            require(34000 <= duration < 60000 and start+duration <= (x[62+12*j] & MASK),
                    'PFI interval outside A reference step')
            gates.append(dict(startUS=start, durationUS=duration))
        x = x[:26] + [z & MASK for z in x[26:31]] + x[31:]
    group = x[-1] >> 61
    previous = [w[-1] & ((1 << 61)-1) for w in (x, y)]
    if x[-1] or y[-1]:
        require(version >= 275 and count == 4 and 1 <= group <= (7 if version >= 294 else 4) and group == y[-1] >> 61 and
                all((group == 1) == (v == 0) for v in previous), 'invalid four-record group')
    key = x[13]
    require(1 <= key <= 68 and (version >= 256 or key == 33) and
            x[12] == y[12] and (key == 34 or (x[12] == 1000 and group <= 4)) and
            x[34] == (x[12] << 32) | key, 'inconsistent A comparator selection')
    step, side = divmod(key - 1, 4)
    sender = dict(src['a'], receipt=x[32:-2])
    prior = previous[0] if version >= 276 else 0
    proof, events, left = validate_metadata(sender, doc['summaries'][0], raw[0], fronts[0],
                                           paired_steps=True, joint_previous=prior)
    require(proof['fields']['InputRecords'] == count, 'different sender and listener counts')
    require(not previous[0] or previous[0] < events[2][0], 'stale A reference')
    right, received, b_master = receiver(y, count, previous=previous[1])
    v = sender['receipt']
    a_master = v[23+12*count] >> 32
    require(x[-5] <= x[16] <= x[14] <= x[17] <= x[18] <= x[19] < x[20] <= x[15] <= x[21]
            <= x[22] <= x[23] <= x[24] <= x[-4] <= x[25] and 0 < a_master <= x[25]-x[24] < 50000
            and x[18]-x[14] < 32000 and x[22]-x[15] < 32000 and x[23]-x[16] < 677000+extra
            and x[20]-x[19] < 645000+extra and 1 <= min(x[26:28]) <= max(x[26:28]) <= 160
            and x[28] in (0, 0x2322) and x[29:31] == [0, 0x640148] and x[31] in ((1, 4 << 32 | 1) if prior else (1,))
            and x[14]-x[16] >= v[28] & MASK and x[20]-x[16] >= v[13] >> 32
            and v[28] >> 32 <= x[-2] < 16*SPAN and not x[-2] % 8
            and x[-2] <= (events[3][0]-events[2][0])*64, 'source comparator and route window')
    require(x[17] <= y[24] and y[64] <= x[18] and x[19] <= y[66] and y[finish-2] <= x[20]
            and x[21] <= y[finish+6] and y[finish+4] <= y[28] <= x[22] and y[finish+4] <= x[24], 'DMA order')
    refs = [events[3], received]
    rows = intervals(refs)
    spacing = [t[-1]-t[0] for t in refs]
    report = dict(version=version, fixture=fixture, sharedTrigger=True, triggerInput='A'+str(side & 1), triggerChoice=key,
                  rising=side < 2, levelMV=(step-8)*5, backplane='PXI_Trig0', externalInputs=False, calibrated=False,
                  physicalChannelsVerified=False, timebaseVerified=False, relativeDelayVerified=False,
                  internalStep=True, recordsPerCard=count, armsPerCard=1, referenceTicks=refs,
                  intervals=rows, spacingTicks=spacing, intervalDeltaTicks=spacing[1]-spacing[0],
                  equalSpacing=all(r['ticksA'] == r['ticksB'] for r in rows),
                  firstGroups=[[v//8 for v, _ in pos] for pos in (left, right)],
                  transferOrder=['B', 'A'], eventMasterUS=[a_master, b_master],
                  masterWindowsUS=[x[24:26], y[finish+3:finish+5]], tableSHA256=[sha256(t).hexdigest() for t in raw],
                  frontPresets=[x[12], y[12]], listenerFront=listener_front(x, y, raw[1], fronts[1], version, front_at=finish+8),
                  listenerWaitPolls=y[at_poll:at_poll+count], armUS=proof['fields']['InputObservedUS'])
    if pulse:
        report.update(pfi1Gates=gates)
    if group:
        report.update(jointPass=group, previousReferenceTicks=previous)
    return report, tag, ids, (left, right)
