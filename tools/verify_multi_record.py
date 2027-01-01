#!/usr/bin/env python3
"""Offline verification of ScopeDesk.Records.2, grouped .3 and single-input .4. No driver, NI software or NumPy."""
import argparse
import hashlib
import json
import math
from pathlib import Path
import struct


MASK = (1 << 61) - 1
DIVIDERS = {1, 15, 16, 17, 18, 19, 20, 25, 36, 37, 38, 40, 50, 80, 125, 500, 2500}


def require(ok, label):
    if not ok:
        raise ValueError(label)


def quad_key(s):
    ch = s['sampledInput']
    band = s.get('bandMHz', 20)
    require(type(ch) is int and ch in (0, 1) and type(band) is int and band in (20, 175, 300) and
            s['divider'] == 1 and 'bus' not in s and s['source'] == 0 and not s['reject'] and
            type(s['input']) is int and s['input'] in (0, 1) and type(s['steps']) is int and
            -100 <= s['steps'] <= 100 and type(s['rising']) is bool, 'ADC selection')
    return 0xd0050000 | {20: 0, 175: 0x4000, 300: 0x8000}[band] | ch


def quad_ticket(s, ordinal):
    # Rebuild the complete comparator selector from the 1 Vpp setup.
    # A quad arm cannot take a dual-input comparator correction.
    require(type(ordinal) is int and 0 < ordinal < 0xffffffff and 'correction' not in s and
            s['hysteresis'] in range(4), 'quad ordinal or comparator')
    step = s['steps']
    n = abs(step)
    side = s['input'] | (not s['rising']) << 1 | (step < 0) << 2
    if n % 2:
        key = 0xe000 | n << 3 | side
    elif n < 40:
        key = 512 + n*4 + side
    elif not n % 20:
        key = 1 + (n//20-2)*8 + side
    else:
        key = 256 + (n-40)*4 + side
    preset = s['holdoff']
    tag = 0x59 if not s['dual'] else (0x5a if not preset else 0x60 + 4*(preset-1))
    tiles = 4 if s['points'] > 65536 else s['points']//4096
    quarter = {250: 1, 500: 2, 750: 3}.get(s['position'], 4)
    return (tag << 56 | (3+quarter) << 53 | tiles << 48 | ordinal << 16 | s['hysteresis'] << 10 | key)


def check_quad(meta):
    s = meta['setup']
    ch = s['sampledInput']
    key = quad_key(s)
    require(meta['layout'] == f'CH{ch} int16 LE, signed 10-bit << 6, raw DMA columns 0 1 2 3'
            and meta['sampleRateHz'] == 5_000_000_000, 'single-input DMA layout or sample rate')
    require(len(meta['scales']) == 2 and meta['scales'][ch]['columns'] == [0, 2, 1, 3] and
            all(row['input'] == k and 0 < row['mvPerCode'] < 10 and 24576 <= row['offsetDAC'] <= 40960
                and abs(row['zeroMV']) < 500 for k, row in enumerate(meta['scales'])), 'input scale')
    require(len(meta['tableSHA256']) == 64 and all(c in '0123456789abcdef' for c in meta['tableSHA256']),
            'factory table identifier')
    internal = 'internalReferenceHz' in meta
    if internal:
        totals = meta['counters']
        require(meta['internalReferenceHz'] == 193_700_000 and 'quad' not in meta and
                s['points'] == 65536 and not s['dual'] and not s['holdoff'] and
                s['rising'] and s['position'] == 500 and s['steps'] == 50 and s['input'] == ch and
                1 <= len(meta['records']) <= 2 and totals['arms'] == 1 and not totals['restarts'] and
                not totals['discarded'] and not totals['overwritten'] and
                totals['triggers'] == totals['received'] == len(meta['records']), 'internal reference')
        for i, rec in enumerate(meta['records']):
            e = rec['event']
            require(e['run'] == e['missed'] == 0 and e['record'] == i and e['number'] == i+1 and
                    rec['ordinal'] == meta['records'][0]['ordinal'], 'internal reference sequence')
    if 'quad' in meta:
        check_calibration(meta, meta['quad'])
    return key


def check_calibration(meta, p, *, reference=False):
    """A saved fit must match the measuring arm or predate a corrected waveform."""
    s = meta['setup']
    ch, key = s['sampledInput'], quad_key(s)
    scale = meta['scales'][ch]
    require(p['binding'] == s['id'] and p['key'] == key and p['digest'] == meta['tableSHA256'] and
            p['scale'] == scale and
            type(p['ordinal']) is int and 0 < p['ordinal'] < 0xffffffff-2 and
            abs(p['zeroCode']) < 128 and p['zeroCode'] == -scale['zeroMV']/scale['mvPerCode'],
            'quad calibration binding')
    r = p['result']
    fit = r['fit']
    require(all(type(c) is int for c in fit['order']) and sorted(fit['order']) == [0, 1, 2, 3] and
            all(len(fit[k]) == 4 for k in ('gain', 'offsetCode', 'skewPS')) and
            all(0.85 <= x <= 1.18 for x in fit['gain']) and abs(math.prod(fit['gain'])-1) < 1e-6 and
            all(abs(x) <= 24 for x in fit['offsetCode']) and
            all(abs(x) <= 55 for x in fit['skewPS']) and abs(sum(fit['skewPS'])) < 1e-5, 'quad coefficients')
    proof = p['confirmation']
    ordinal = meta['records'][0]['ordinal']
    require(p['ordinal'] == ordinal if reference else proof['ordinal'] < ordinal, 'calibration arm')
    require(type(proof['ordinal']) is int and proof['ordinal'] == p['ordinal'] + 1 and
            len(proof['checks']) == 3 and abs(r['trainingHz']-193.7e6) <= 3e6, 'rearm proof')
    for j, result in enumerate([r, *proof['checks']]):
        require(result['fit'] == fit and result['trainingHz'] == r['trainingHz'] and
                result['groupsPerSet'] == (32768 if j else 16384) and
                abs(result['validationHz']-193.7e6) <= 3e6 and
                abs(r['trainingHz']-result['validationHz']) <= max(10000, r['trainingHz']*1e-4) and
                -240 <= result['beforeDBc'] <= 0 and
                -240 <= result['afterDBc'] <= max(-58, result['beforeDBc']-6) and
                0 <= result['maxGainError'] <= .004 and 0 <= result['maxOffsetCode'] <= .6 and
                0 <= result['maxSkewPS'] <= 3, 'quad validation')


def coordinate(record, n, pre, divider, coarse, density=1):
    """Recover time zero from START, REF, SYNC, TDC and STOP, including odd STOPs."""
    h, t = record['header'], record['timing']
    require(len(h) == 32 and h[0] == 0x14D524543 and
            all(type(v) is int and 0 <= v < 1 << 64 for v in h), 'receipt')
    require([w >> 61 for w in h[16:21]] == [2, 3, 7, 0 if coarse else 5, 4], 'tags')
    start, ref, sync, fine, stop = [x & MASK for x in h[16:21]]
    require(0 < start < ref == sync == h[15] == t['referenceTicks'], 'reference')
    delta = ref - start
    deep = n > 65536
    transfer = 3872 if n == 4096 else n//2 + 32
    lead = (pre+160)//16 if deep else (transfer+pre//2)//8
    require(lead * divider <= delta < (1 << 49), 'prefill')
    post = (n-pre+128)//16 * divider if deep else ((2*transfer-pre//2)//8 + 8)*divider+1
    expected = (delta + post) // divider
    blocks = h[22] // 64
    require(expected <= blocks <= expected + 8 and blocks * 64 == h[22], 'written length')
    require(stop in (blocks, blocks % 2**32), 'STOP')
    if coarse:
        require(fine == 0 and all(t[k] == 0 for k in
                ('minCode', 'maxCode', 'rawCode', 'clampedCode', 'phase')), 'unexpected fine code')
        ratio, unit = delta * 8, divider
    else:
        # Check the association before deriving a sample coordinate. A
        # different event can have the same phase and low eight bits.
        offset = (fine >> 12) - ref
        require(fine and (offset == -19 or 0 <= offset < 128 * divider), 'unrelated TDC event')
        lo, hi = t['minCode'], t['maxCode']
        require(60 <= lo < hi <= 200 and (fine & 255) == t['rawCode'], 'TDC bounds')
        code = min(hi, max(lo, fine & 255))
        phase = (fine >> 8) & 15
        require(code == t['clampedCode'] and phase == t['phase'], 'TDC phase')
        ratio, unit = (delta * 16 + phase) * (hi - lo) - code + lo, 2 * divider * (hi - lo)
    group, rem = divmod(ratio, unit)
    require((group, rem, unit, divider) ==
            (t['referenceGroup'], t['groupNumerator'], t['groupDenominator'], t['divisor']), 'TDC position')
    first = 2 * group - pre
    earliest = (blocks + 1) // 2 * 32 - (n + 288) if deep else 0
    require(0 <= earliest <= first and first + n + 64 <= blocks * 16, 'slot guards')
    zero = (2 * group - first) + 2 * rem / unit
    require(0 <= zero < n and abs(zero - pre) < 2 and
            math.isclose(zero*density, record['triggerSample'], rel_tol=0, abs_tol=1e-7), 'sample coordinate')
    return zero, blocks % 2


def check_tail(raw, index, n, first_group):
    """The noisy two-input square fixture should not repeat a 64-byte block.

    Check the last eight visible half-lines and the physical half-line
    boundaries, including cropped records whose first pair is unaligned.
    Never apply this signal-specific test to arbitrary user recordings.
    """
    length = min(65536, n*4)
    raw.seek((index+1)*4*n-length)
    tail = raw.read(length)
    require(len(tail) == length, 'truncated square tail')
    offsets = {length-i*64-shift for i in range(1, 9)
               for shift in (0, first_group*8 % 64)}
    for offset in sorted(offsets):
        window = tail[offset:offset+64]
        other = tail.find(window)
        require(other == offset, f'repeated tail block in record {index+1}, lag {offset-other} bytes')
    return len(offsets)


def check_edge(raw, index, n, zero, divider, scale, rising):
    """Test fixture only. PFI 1 at 1 kHz via a 10x probe to CH 0, 150 mV."""
    def sample(i):
        addr = 4 * n * index + (i // 2) * 8 + (i % 2) * (2 if divider == 1 else 4)
        raw.seek(addr)
        code, = struct.unpack('<h', raw.read(2))
        return (code >> 6) * scale['mvPerCode'] + scale['zeroMV']

    origin = int(zero)
    span = max(6, 640 // divider)
    points = [(i, sample(i)) for i in range(max(0, origin-span), min(n, origin+span+1))]
    crossings = [i + (150-a)/(b-a) for (i, a), (_, b) in zip(points, points[1:])
                 if (a < 150 <= b if rising else a >= 150 > b)]
    require(len(crossings) == 1, 'missing or ambiguous CH 0 edge near REF')
    # In particular, an odd final STOP at 1 MS/s once left 16 stale samples.
    # Compare each of those samples with the phase of the *observed* edge.
    period = 2_500_000 / divider
    checked = 0
    for i in range(n - 16, n):
        phase = (i - crossings[0]) % period
        if min(phase, abs(phase - period / 2), period-phase) < max(3, 500 / divider):
            continue
        high = (phase < period / 2) == rising
        level = sample(i)
        require(275 < level < 370 if high else -40 < level < 50, 'last 16 samples disagree with square')
        checked += 1
    return (crossings[0]-zero)*0.4*divider, checked


def check_arm(record, s, index, physical, previous):
    a, e, h = record['arm'], record['event'], record['header']
    u, role = record['ordinal'], s.get('bus', 0)
    preset = s['holdoff']
    ticks = (0, 390625, 781250, 1562500, 3125000)[preset]
    flags = (0x1002 if s['source'] == 4 else s['source']) | (s['reject'] << 2)
    io = ((0x51600000 if flags else 0), 0x53ac0000, 0x53ca0000)[role] | flags
    if 'sampledInput' in s:
        io = quad_key(s)
    tag = 0x59 if not s['dual'] else (0x5a if not preset else 0x60 + 4*(preset-1))
    quarter = {250: 1, 500: 2, 750: 3}.get(s['position'], 4)
    require(h[2] >> 56 == tag and (h[2] >> 53) & 7 == 3+quarter and
            (h[2] >> 48) & 31 == (4 if s['points'] > 65536 else s['points']//4096) and (h[2] >> 16) & 0xffffffff == u, 'group ticket')
    require(u == a['ordinal'] == a['armed'] == a['stopped'] and a['io'] == io and a['role'] == role and
            a['count'] == physical and 0 < a['armedUS'] == e['armedUS'] <= a['stoppedUS'] and
            e['missed'] == e['run'] == 0 and e['record'] == index % physical and
            a['holdoffTicks'] == (ticks if physical == 2 and role != 2 else 0), 'finite arm')
    if role == 1:
        require(a['peerOrdinal'] > 0 and 0 < a['peerReadyUS'] <= a['enabledUS'] <= a['armedUS'] and
                a['armedUS']-a['peerReadyUS'] < 250000 and a['peerClosed'] == u and
                a['idleChecks'] == 2 and a['stoppedUS'] <= a['releasedUS'] and
                a['enableRead'] in (0, 0x2322), 'source release')
    else:
        require(not any(a[k] for k in ('peerOrdinal', 'peerReadyUS', 'enabledUS', 'releasedUS',
                                        'idleChecks', 'enableRead', 'peerClosed')), 'unexpected shared drive')
    if role == 2:
        require(a['ready'] == u and a['armedUS'] <= a['readyUS'] <= a['stoppedUS'] and
                64 <= a['readyBytes'] < 1 << 56 and not a['readyBytes'] % 8, 'receiver not ready')
    else:
        require(not any(a[k] for k in ('ready', 'readyUS', 'readyBytes')), 'unexpected receiver')
    if a['testOnUS']:
        require(role == 2 and a['testChecks'] == 2 and
                a['readyUS'] <= a['testOnUS'] <= a['testOffUS'] <= a['stoppedUS'] and
                a['testOffUS'] - a['testOnUS'] <= 1000000, 'fixture release')
    else:
        require(not (a['testOffUS'] or a['testChecks']), 'unexpected fixture')
    if previous:
        last = previous['arm']
        require(previous['event']['number'] + 1 == e['number'] and
                (a == last if index % physical else
                 u == last['ordinal'] + 1 and last['stoppedUS'] < a['armedUS']), 'group discontinuity')
        if record['segment']:
            require(h[15] - previous['header'][15] + (role == 2) >= ticks, 'holdoff')


def verify(folder, square=False, receiver=False):
    meta = json.loads((folder/'records.json').read_text())
    s = meta['setup']
    n, d, position = s['points'], s['divider'], s['position']
    records = meta['records']
    role, segments = s.get('bus', 0), (2 if s['dual'] else 1)
    grouped = bool(role or s['dual'])
    quad = 'sampledInput' in s
    density = 2 if quad else 1
    slots = {4096: 8192, 16384: 8192, 65536: 2048}.get(n, 2**29 // (n + 288))
    physical = 2 if s['dual'] and slots >= 2 else 1
    capacity = max(segments, (min(32, slots) if role else slots) // segments * segments)
    require(role in (0, 1, 2) and (role == 2) == receiver and s['holdoff'] in range(5) and
            (not s['holdoff'] or s['dual']) and meta['format'] ==
            ('ScopeDesk.Records.4' if quad else 'ScopeDesk.Records.3' if grouped else 'ScopeDesk.Records.2'), 'record mode')
    require((((grouped or quad) and n in (4096, 16384, 65536)) or n in (2**29-288, 2**28-288) or (2**18 <= n <= 2**28 and n & (n - 1) == 0)) and d in DIVIDERS and
            0 <= position <= 1000 and 1 <= len(records) <= capacity and not len(records) % segments, 'geometry')
    if grouped:
        totals = meta['counters']
        require(not totals['overwritten'] and totals['triggers'] == totals['received'] + totals['discarded']
                and totals['received'] == records[-1]['event']['number'] >= len(records), 'group totals')
    if quad:
        require(not square, 'the two-input square check does not accept single-input records')
        key = check_quad(meta)
    else:
        require('quad' not in meta and 'internalReferenceHz' not in meta and meta['sampleRateHz'] == (5_000_000_000+d)//(2*d), 'rate')
        layout = 'CH0[n,n+1] CH1[n,n+1]' if d == 1 else 'CH0[n] CH1[n] CH0[n+1] CH1[n+1]'
        require(meta['layout'] == 'chronological int16 LE, signed 10-bit << 6, ' + layout, 'ADC layout')
    if square:
        require(s['input'] == 0 and s['source'] == 0 and s['steps'] == 60 and not s['reject'], 'test setup')
    deep = n > 65536
    pre = 16*min(n//16 - (256 if deep else 1), max(256 if deep else 0, (n//16*position+500)//1000))
    pages = (4*(n+288)-256+491519)//491520
    digest = hashlib.sha256()
    path = folder/'samples.i16le'
    require(path.stat().st_size == len(records)*4*n, 'raw file length')
    lowbits = int.from_bytes(b'\x3f\x00' * (1 << 19), 'little')
    last = None
    odd = tail = blocks_checked = 0
    offsets = []
    with path.open('rb') as raw:
        for chunk in iter(lambda: raw.read(1 << 20), b''):
            digest.update(chunk)
            require(not int.from_bytes(chunk, 'little') & lowbits, 'unaligned ADC word')
        require(digest.hexdigest() == meta['sha256'], 'SHA-256')
        for i, record in enumerate(records):
            h, e = record['header'], record['event']
            if grouped:
                check_arm(record, s, i, physical, last)
            internal = 'internalReferenceHz' in meta
            pulsed = internal and h[23] == 0x35524732
            zero, half = coordinate(record, n, pre, d, pulsed or role == 2 or s['source'] in (2, 3), density)
            if quad:
                require(h[2] == quad_ticket(s, record['ordinal']), 'single-input trigger ticket')
                require(h[21] == key and h[23] in ((0x35524731, 0x35524732) if internal else (0,))
                        and h[23] == records[0]['header'][23],
                        'ADC mode, input or internal reference mismatch')
            require(h[1] == s['id']['registryID'] and (h[3] & 0xffffffff) == n//2 and
                    h[3] >> 32 == e['transfers'] and (e['transfers'] == pages + 1 if deep else 1 <= e['transfers'] <= 4), 'binding or page count')
            require(0 < record['ordinal'] <= 0xffffffff and record['segment'] == i % segments and
                    0 <= e['missed'] < e['number'] and 0 <= e['record'] < (1 if slots == 1 else 2*slots) and
                    min(e['run'], e['backlog'], e['dmaUS']) >= 0 and
                    0 <= e['armedUS'] <= e['observedUS'] <= e['readUS'] <= e['publishedUS'], 'event order')
            if last is not None:
                a = last['event']
                require(last['header'][15] == h[14] < h[15] and a['number'] < e['number'] and
                        a['publishedUS'] <= e['publishedUS'] and
                        (last['ordinal'] < record['ordinal'] or
                         (last['ordinal'] == record['ordinal'] and e['number'] - a['number'] - 1 == e['missed']
                          and (a['run'], a['record']) < (e['run'], e['record']))), 'inter-record continuity')
            if square:
                first_group = record['timing']['referenceGroup'] - pre//2
                blocks_checked += check_tail(raw, i, n, first_group)
                offset, checked = check_edge(raw, i, n, zero, d, meta['scales'][0], s['rising'])
                offsets.append(offset)
                tail += checked
            odd += half
            last = record
    report = dict(records=len(records), points=n*density, divider=d, before=pre*density, after=(n-pre)*density,
                  odd_stops=odd, raw_bytes=4*n*len(records), receipts_per_record=pages+1 if deep else 1)
    if quad:
        report.update(sampled_input=s['sampledInput'], rate_hz=5_000_000_000, correction='quad' in meta,
                      internal_reference='internalReferenceHz' in meta)
    if offsets:
        report.update(crossing_minus_ref_ns=[round(min(offsets), 3), round(max(offsets), 3)],
                      checked_tail_samples=tail, checked_tail_blocks=blocks_checked)
    if grouped:
        report.update(segments=segments, records_per_arm=physical, holdoff=s['holdoff'],
                      comparator_ticks=records[0]['arm']['holdoffTicks'])
    if role == 1:
        peer = folder/'receiver'
        require(peer.is_dir() and not peer.is_symlink(), 'missing receiver')
        report['receiver'] = verify(peer, receiver=True)
        rx = json.loads((peer/'records.json').read_text())
        t = rx['setup']
        require(all(t[k] == s[k] for k in ('points', 'divider', 'position', 'dual', 'holdoff')) and
                all(s['id'][k] == t['id'][k] for k in ('controller', 'switchID')) and
                all(s['id'][k] != t['id'][k] for k in ('registryID', 'serviceID', 'port', 'bdf')) and
                len(rx['records']) == len(records), 'member identity')
        prior, errors = None, []
        for a, b in zip(records, rx['records']):
            tx, listener = a['arm'], b['arm']
            require(tx['peerOrdinal'] == listener['ordinal'] and tx['peerReadyUS'] == listener['readyUS'] and
                    listener['stoppedUS'] <= tx['releasedUS'] and a['event']['number'] == b['event']['number'] and
                    (not listener['testOnUS'] or listener['testOnUS'] >= tx['armedUS']), 'unmatched receiver')
            offset = a['header'][15] - b['header'][15]
            if prior is not None:
                errors.append(abs(offset-prior))
            prior = offset
        require(max(errors, default=0) <= 1, 'shared REF interval')
        report['max_tick_error'] = max(errors, default=None)
    return report


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('folder', type=Path)
    parser.add_argument('--square', action='store_true', help='also check 1 kHz via 10x to CH 0 at 150 mV')
    cli = parser.parse_args()
    try:
        print(json.dumps(verify(cli.folder, cli.square), indent=2))
    except (ValueError, KeyError, TypeError, OSError, IndexError, struct.error) as error:
        parser.error(str(error))
