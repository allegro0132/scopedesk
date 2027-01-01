#!/usr/bin/env python3
"""Check complete P3 PFI 1 -> 10x -> P2 CH 0 runs from live-bus-pfi1-10x.

Consumes JSON on disk only. No hardware access. A complete matrix is 16
record lengths x 5 holdoffs at full rate, one edge pair per input file.
CLI reports contain no samples. For raw archives use verify_multi_record.py.
"""
import argparse
import json
from pathlib import Path

if __package__:
    from .verify_multi_record import DIVIDERS, require
else:
    from verify_multi_record import DIVIDERS, require

LENGTHS = (4096, 16384, 65536) + tuple(1 << b for b in range(18, 28)) + (2**28-288, 2**28, 2**29-288)
HOLDS = (0, 2500, 5000, 10000, 20000)


def verify(d):
    """Return only statistics. Keep the original service identities local."""
    n, divider, hold = d['points'], d['divider'], d['holdoffUS']
    count, requested = d['recordsPerGroup'], d['requested']
    a, b = d['source'], d['listener']
    require((a['port'], b['port']) == (2, 3) and d['input'] == 'CH 0' and d['fixture'] is True and
            all(a[k] == b[k] != 0 for k in ('switchID', 'controller')) and
            all(a[k] != b[k] and min(a[k], b[k]) > 0 for k in ('serviceID', 'registryID')), 'wiring')
    require(n in LENGTHS and divider in DIVIDERS and hold in HOLDS and
            count in (1, 2) and (count == 2 or hold == 0) and
            0 <= d['position'] <= 1000 and type(d['rising']) is bool, 'settings')
    slots = {4096: 8192, 16384: 8192, 65536: 2048}.get(n, 2**29//(n+288))
    physical = min(slots, count)
    arms = count//physical
    require(d['recordsPerArm'] == physical and d['splitPair'] == (arms == 2) and
            1 <= requested <= (4 if n <= 2**27 else 1) and d['seconds'] > 0 and not d['stopped'] and
            requested == d['completed'] == len(d['groups']), 'incomplete group')
    kept = min(requested*count, max(count, min(32, slots)//count*count))
    require(kept == d['capacity'] == d['retained'] and kept+d['replaced'] == requested*count, 'retention')
    last_arm, last_ref = {}, None
    periods, errors, waits, pulses, jumps = [], [], [], [], []
    for i, group in enumerate(d['groups']):
        require(group['complete'] and not group['partial'], 'partial')
        source, listener = group['source'], group['listener']
        for role, member in enumerate((source, listener), 1):
            c = member['counters']
            require(c['triggers'] == c['received'] == (i+1)*count and
                    c['overwritten'] == c['discarded'] == c['restarts'] == 0 and
                    c['arms'] == (i+1)*arms and c['armedUS'] > 0 and c['gapUS'] >= 0 and
                    len(member['records']) == count and len(member['arms']) == arms, 'counts')
            for stamp in member['arms']:
                order = stamp['ordinal']
                require(stamp['role'] == role and order == stamp['armed'] == stamp['stopped'] > 0 and
                        stamp['io'] == (0x53ac0000 if role == 1 else 0x53ca0000) and
                        stamp['count'] == physical and 0 < stamp['armedUS'] <= stamp['stoppedUS'] and
                        stamp['holdoffTicks'] == (hold*625//4 if physical == 2 and role == 1 else 0),
                        'arm or holdoff')
                if role in last_arm:
                    prior = last_arm[role]
                    require(prior['ordinal']+1 == order and prior['stoppedUS'] < stamp['armedUS'], 'arm order')
                last_arm[role] = stamp
            for j, record in enumerate(member['records']):
                event, stamp = record['event'], member['arms'][j//physical]
                require(record['segment'] == j and event['record'] == j % physical and
                        record['ordinal'] == stamp['ordinal'] and event['run'] == event['missed'] == 0 and
                        record['id'] == event['number'] == i*count+j+1 and
                        0 < record['begin'] < record['ref'] < 1 << 61 and
                        0 < record['zero'] < n and event['transfers'] > 0 and
                        stamp['armedUS'] == event['armedUS'] <= event['observedUS'] <= event['readUS'] <=
                        event['publishedUS'], 'event')
        for x, y in zip(source['arms'], listener['arms']):
            require(y['ready'] == y['ordinal'] == x['peerOrdinal'] and 64 <= y['readyBytes'] < 1 << 56 and
                    y['readyBytes'] % 8 == 0 and y['armedUS'] <= y['readyUS'] == x['peerReadyUS'] <=
                    x['enabledUS'] <= x['armedUS'] < y['readyUS']+250000, 'permission')
            require(x['idleChecks'] == 2 and x['enableRead'] in (0, 0x2322) and
                    x['peerClosed'] == x['ordinal'] and max(x['stoppedUS'], y['stoppedUS']) <= x['releasedUS'] and
                    not any(y[k] for k in ('enabledUS', 'releasedUS', 'peerClosed', 'idleChecks', 'enableRead')),
                    'backplane release')
            require(x['armedUS'] <= y['testOnUS'] < y['testOffUS'] <= y['stoppedUS'] and
                    y['testOffUS']-y['testOnUS'] <= 1000000 and y['testChecks'] == 2 and
                    not any(x[k] for k in ('testOnUS', 'testOffUS', 'testChecks')), 'PFI release')
            waits.append(x['armedUS']-y['readyUS'])
            pulses.append(y['testOffUS']-y['testOnUS'])
        intervals = []
        for j, (tx, rx) in enumerate(zip(source['records'], listener['records'])):
            refs = tx['ref'], rx['ref']
            if last_ref:
                dx, dy = (t-old for t, old in zip(refs, last_ref))
                require(min(dx, dy) > 0 and abs(dx-dy) <= 1, 'REF interval')
                intervals.append(dx-dy)
                if j:
                    require(dx >= hold*625//4, 'early second edge')
                    periods.append(dx)
            last_ref = refs
            jump = (tx['afterMV']-tx['beforeMV'])*(1 if d['rising'] else -1)
            require(80 < jump < 430 and (divider > 25 or jump > 250), 'edge polarity or amplitude')
            jumps.append(jump)
        require(intervals == group['intervalErrorTicks'], 'reported delta')
        errors.extend(intervals)
    return dict(points=n, holdoffUS=hold, arms=arms*requested, records=count*requested,
                intervalTicks=periods, maxDifferenceTicks=max(map(abs, errors), default=0),
                maxWaitUS=max(waits), maxOutputUS=max(pulses), minStepMV=round(min(jumps), 2),
                seconds=round(d['seconds'], 6))


def matrix(reports):
    rows, pins = {}, set()
    for d in reports:
        row = verify(d)
        key = row['points'], row['holdoffUS']
        require(d['divider'] == 1 and d['requested'] == 1 and row['records'] == 2 and
                key not in rows, 'duplicate or non-matrix trial')
        pins.add(tuple(d[side][k] for side in ('source', 'listener')
                       for k in ('controller', 'switchID', 'registryID', 'serviceID')))
        if row['arms'] == 1:
            # A 1 kHz source and a 6.4 ns tick give 156,250 ticks per
            # period. When holdoff expires exactly on the edge it is too
            # early for the comparator. Check for extra missed periods too.
            busy = max(row['holdoffUS']*625//4, (row['points']+288)//16)
            first = busy//156250+1
            require(abs(row['intervalTicks'][0]-156250*first) <= 1, 'unexpected square period')
        rows[key] = row
    require(len(pins) == 1 and set(rows) == {(n, h) for n in LENGTHS for h in HOLDS}, 'missing trials or rebind')
    return dict(pointsPerInput=list(LENGTHS), holdoffUS=list(HOLDS), trials=len(rows),
                armsPerModule=sum(r['arms'] for r in rows.values()),
                recordsPerModule=sum(r['records'] for r in rows.values()),
                rawBytesBothModules=sum(8*r['records']*r['points'] for r in rows.values()),
                maxDifferenceTicks=max(r['maxDifferenceTicks'] for r in rows.values()),
                minStepMV=min(r['minStepMV'] for r in rows.values()),
                maxWaitUS=max(r['maxWaitUS'] for r in rows.values()),
                maxOutputUS=max(r['maxOutputUS'] for r in rows.values()),
                edgeIntervalsTicks=[[rows[n, h]['intervalTicks'][0] for h in HOLDS] for n in LENGTHS])


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('files', nargs='+', type=Path)
    parser.add_argument('--matrix', action='store_true', help='Require all 80 full-rate edge-pair trials on one binding')
    args = parser.parse_args()
    docs = [json.loads(f.read_text()) for f in args.files]
    print(json.dumps(matrix(docs) if args.matrix else [verify(d) for d in docs], indent=2, allow_nan=False))
