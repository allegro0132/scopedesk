"""Check a ScopeDesk trigger CSV against the event packets in one full-rate file.

This reads a recording once. It validates the entire archive first, including
all ADC pages. Reported intervals use the nominal tick, never a common epoch.
"""
import argparse
from base64 import b64decode
from fractions import Fraction
from hashlib import sha256
from io import BytesIO
import json
import math
from pathlib import Path
import re
import struct

if __package__:
    from . import verify_full_analog, verify_input, verify_joint_input, verify_manual, verify_paired, verify_burst
    from .verify_reference_time import check, unique, virtual_bindings, compare as compare_json
else:
    import verify_full_analog, verify_input, verify_joint_input, verify_manual, verify_paired, verify_burst
    from verify_reference_time import check, unique, virtual_bindings, compare as compare_json

HEADER = ('record,card,start_ticks,reference_ticks,since_first_ticks,previous_ticks,'
          'tdc_whole_ticks,tdc_numerator,tdc_denominator,nominal_interval_ns,'
          'holdoff_ticks,above_holdoff_ticks,source,timebase_verified,file_sha256')
LIMIT = 16384


def packets(words, count, coarse):
    fields = {2: [], 3: []}
    if not coarse:
        fields[5] = []
    for word in words[32:32+count*(4 if coarse else 5)]:
        kind, value = divmod(word, 1 << 61)
        if kind in fields:
            fields[kind].append(value)
    check(all(len(v) == count for v in fields.values()), 'missing timestamps')
    return list(zip(fields[2], fields[3], fields.get(5, [None]*count)))


def rows(events, card, pair, hold, table, source, digest):
    high, low = struct.unpack_from('<II', b64decode(table['numeric'], validate=True), 8040)
    check(0 <= low < high <= 255, 'TDC bounds')
    width = high-low
    previous = prior_time = None
    result = []
    for i, (start, ref, fine) in enumerate(events):
        check(0 < start < ref < 1 << 61 and (not i or start > previous), 'event order')
        label = ('AB' if pair else card) + str(i+1)
        row = [label, card, str(start), str(ref), str(ref-events[0][1]), '', '', '', '', '',
               str(hold) if hold else '', '', source, 'false', digest]
        now = Fraction(ref)
        if fine is not None:
            phase, code = divmod(fine % 4096, 256)
            now += Fraction(phase*width + low - min(high, max(low, code)), 16*width)
        if i:
            delta = now - prior_time
            gap = ref-previous
            check(gap >= hold and delta > 0, 'reference interval')
            row[5] = str(gap)
            if fine is not None:
                whole, rest = divmod(delta, 1)
                units = rest*(16*width)
                check(units.denominator == 1, 'TDC fraction')
                row[6:9] = map(str, (whole, int(units), 16*width))
            row[9] = float(delta*Fraction(32, 5))
            if hold:
                row[11] = str(gap-hold)
        previous, prior_time = ref, now
        result.append(row)
    return result


def expected(path, fixture=False, *, origin=None, fronts=None, event_context=None, acquisition=None):
    suffix = path.suffix.lower()
    pair = suffix == '.pxjoint'
    burst = suffix == '.pxburst'
    manual = suffix in ('.pxmanual', '.pxreturn')
    single = suffix in ('.pxinput', '.pxpassive')
    check(path.is_file() and not path.is_symlink(), 'regular recording required')
    check(pair or burst or manual or single or suffix == '.pxfast', 'full-rate archive required')
    limit = (max(verify_paired.PAIRED_SIZES) if pair else
             verify_full_analog.HEADER + (848 if burst or suffix in ('.pxinput', '.pxmanual') else 106)*verify_full_analog.PAGE)
    with path.open('rb') as handle:
        raw = handle.read(limit+1)
    check(0 < len(raw) <= limit, 'recording size')
    handle = BytesIO(raw)
    count = 2
    hold = 0
    details = {} if acquisition is not None else None
    if pair:
        reader = verify_joint_input if raw[:8] in verify_paired.FIXED_FILES else verify_paired
        kwargs = dict(context=details) if reader is verify_joint_input else {}
        report = reader.verify(handle, fixture=fixture, **kwargs)
        hold = report.get('holdoffTicks', 0)
        count = report.get('recordsPerCard', 2)
    elif burst:
        check(not fixture, 'burst provenance')
        report = verify_burst.read_file(handle)
        count = len(report['referenceTicks'])
    elif single:
        check(fixture == (suffix == '.pxpassive'), 'input provenance')
        report = verify_input.read_file(handle, fixture=fixture, context=details)
        count = len(report['referenceTicks'])
        hold = report['receipt']['fields'].get('InputHoldoffTicks', 0)
    elif manual:
        check(not fixture, 'manual provenance')
        report = verify_manual.read_file(handle, step=suffix == '.pxreturn', context=details)
        count = len(report['referenceTicks'])
    else:
        report = verify_full_analog.verify(handle, fixture=fixture)
    length, = struct.unpack_from('<Q', raw, 8)
    src = json.loads(raw[48:48+length], object_pairs_hook=unique)['source']
    if suffix == '.pxreturn':
        src = src['local']
    source = src['source']
    check(source == ('fixture' if fixture else 'directDMA'), 'source tag')
    if virtual_bindings(src, return_step=(suffix=='.pxreturn')):
        source = 'simulation'
    check(count in (1, 2, 4, 8, 16), 'record count')
    digest = sha256(raw).hexdigest()
    if origin is not None:
        tables = [s['table'] for s in ((src['a'], src['b']) if pair else (src,))]
        proof = dict(encodedOrigin=src['source'], displayOrigin=source,
                     evidence='fixtureTag' if fixture else
                              'virtualBindingsAndRegistryIDs' if source=='simulation' else 'fileOnly',
                     hardwareVerified=False, simulated=source in ('fixture', 'simulation'),
                     cards=[t['card'] for t in tables], registryIDs=[t['registryID'] for t in tables])
        if src.get('bindings') is not None:
            proof['bindings'] = src['bindings']
        origin.update(provenance=proof, fileSHA256=digest, recordsPerCard=count,
                      totalReferences=count*len(tables))
    cards = []
    for idx, channel in enumerate((src['a'], src['b']) if pair else (src,)):
        table = channel['table']
        if pair:
            # The emitter stores twelve words per step before its event table.
            # The listener stores two words per step. Fixed inputs use offset 96.
            start = 96
            if raw[:8] in verify_paired.STEP_FILES:
                start = 88+2*count if idx else 52+12*count
            words = channel['words'][start:start+38+5*count]
        else:
            words = (channel['receipt'][20+12*count:] if burst else channel['receipt'][12+2*count if manual else 16:]
                     if manual or single else channel['events'])
        events = packets(words, count, manual or idx == 1)
        if event_context is not None:
            # Supply only packets from the same validated snapshot. The
            # independent time-window checker must not reopen the file.
            event_context.append((events, table, channel.get('words' if pair else 'receipt'), raw[:8]))
        cards.append(rows(events, table['card'], pair, 0 if idx else hold, table, source, digest))
    if fronts is not None:
        for device in ((src['a'], src['b']) if pair else (src,)):
            fronts.append((device['table'], device['front']))
    if acquisition is not None:
        # Report and event data must come from the same checked byte image.
        acquisition.update(report=report, context=details, header=raw[:8])
    return [entry for record in zip(*cards) for entry in record]


def compare(raw, want):
    check(0 < len(raw) <= LIMIT and raw.endswith(b'\n'), 'CSV size or terminator')
    lines = raw.decode('ascii').split('\n')
    check(lines[0] == HEADER and len(lines) == len(want)+2, 'CSV header or record count')
    for line, row in zip(lines[1:-1], want):
        fields = line.split(',')
        check(len(fields) == len(row), 'column count')
        for i, (value, ref) in enumerate(zip(fields, row)):
            if type(ref) is float:
                check(re.fullmatch(r'[0-9]{1,20}(\.[0-9]{1,24})?([eE][+-]?[0-9]{1,3})?', value)
                      and math.isclose(float(value), ref, rel_tol=1e-15, abs_tol=1e-12),
                      'nominal time')
            else:
                check(value == ref, 'trigger field '+HEADER.split(',')[i])


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('recording', type=Path)
    parser.add_argument('csv', type=Path)
    parser.add_argument('--fixture', action='store_true', help='require a fixture-tagged source')
    parser.add_argument('--origin', type=Path, help='compare a PXIeHost record-origin report')
    args = parser.parse_args()
    origin = {}
    data = expected(args.recording, args.fixture, origin=origin)
    if args.origin:
        with args.origin.open('rb') as report:
            raw = report.read(4097)
        check(len(raw)<=4096, 'oversize origin report')
        compare_json(json.loads(raw, object_pairs_hook=unique), origin, 'origin')
    with args.csv.open('rb') as report:
        compare(report.read(LIMIT+1), data)
    print('Verified', len(data), 'references and complete recording', data[0][-1])
