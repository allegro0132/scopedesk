"""Check the host's lanes-timing JSON against one immutable recording.

Select the strict reader by file type first. The time comparison uses integer
picosecond fractions referenced directly to the saved absolute counter. No
device, driver, local calibration cache or NI library is required.
"""
import argparse
from base64 import b64decode
from fractions import Fraction
from hashlib import sha256
from io import BytesIO
import json
import math
from pathlib import Path
import struct

if __package__:
    from . import verify_input, verify_edge_record, verify_full_analog, verify_paired, verify_joint_input, verify_burst
else:
    import verify_input, verify_edge_record, verify_full_analog, verify_paired, verify_joint_input, verify_burst


def check(ok, message):
    if not ok:
        raise ValueError(message)


def unique(rows):
    d = dict(rows)
    check(len(d) == len(rows), 'duplicate key')
    return d


def compare(actual, expected, key='timing'):
    if type(expected) is float:
        # Swift JSON can emit an integral Double without a decimal point.
        check(type(actual) in (int, float) and abs(actual) < 1e18 and
              math.isclose(actual, expected, abs_tol=1e-10, rel_tol=1e-15), key)
        return
    check(type(actual) is type(expected), key + ' type')
    if type(expected) is dict:
        check(actual.keys() == expected.keys(), key + ' fields')
        for k in expected:
            compare(actual[k], expected[k], key+'.'+k)
    elif type(expected) is list:
        check(len(actual) == len(expected), key + ' length')
        for i, x in enumerate(expected):
            compare(actual[i], x, key+'['+str(i)+']')
    else:
        check(actual == expected, key)


def virtual_bindings(source, *, return_step=False):
    """Display-only classification on an already validated full-rate source."""
    if source.get('source') != 'directDMA' or source.get('bindings') != ['0x111', '0x112']:
        return False
    channels = [source['a'], source['b']] if 'a' in source else [source]
    boards = [(s['table']['card'], s['table']['registryID']) for s in channels]
    if return_step and boards == [('B','0x1c8')]:
        return True  # Both offset-return tests use the same virtual endpoint.
    return boards in ([('A','0x1c8')], [('B','0x1c9')], [('A','0x1c8'),('B','0x1c9')])


def read_source(path, fixture):
    suffix = path.suffix.lower()
    check(path.is_file() and not path.is_symlink(), 'regular source file required')
    if suffix == '.pxedge':
        limit = 1024**2
    elif suffix == '.pxjoint':
        limit = max(verify_paired.PAIRED_SIZES)
    elif suffix in ('.pxfast','.pxpassive','.pxinput','.pxburst'):
        pages = 848 if suffix in ('.pxinput', '.pxburst') else 106
        limit = verify_full_analog.HEADER + pages * verify_full_analog.PAGE
    else:
        raise ValueError('analog record required')
    with path.open('rb') as file:
        raw = file.read(limit+1)
    check(0 < len(raw) <= limit, 'record size')
    count = 2
    pre = 1024 if suffix == '.pxedge' else 1280000
    simulated = fixture
    if suffix == '.pxedge':
        src = json.loads(raw, object_pairs_hook=unique)
        t = src['table']
        verify_edge_record.verify_capture(src, t['card'], t['registryID'], t['version'],
                                          'fixture' if fixture else 'driverCache')
        words = src['events']
    else:
        f = BytesIO(raw)
        if suffix == '.pxjoint':
            reader = verify_joint_input if raw[:8] in verify_paired.FIXED_FILES else verify_paired
            report=reader.verify(f, fixture=fixture)
            pre=report.get('pretriggerGroups',pre)
            count=report.get('recordsPerCard',2)
        elif suffix == '.pxburst':
            check(not fixture,'burst provenance')
            count = len(verify_burst.read_file(f)['referenceTicks'])
        elif suffix == '.pxfast':
            verify_full_analog.verify(f, fixture=fixture)
        else:
            check(fixture == (suffix=='.pxpassive'), 'wrong source type')
            result = verify_input.read_file(f, fixture=fixture)
            count = len(result['referenceTicks'])
            code = result['receipt']['fields'].get('InputOrigin',0)
            pre = (1280000,659984,1319968,1979952)[code]
        length, = struct.unpack_from('<Q',raw,8)
        src = json.loads(raw[48:48+length], object_pairs_hook=unique)['source']
        simulated = fixture or virtual_bindings(src)
        if suffix == '.pxjoint':
            src = src['a']
            start = 52+12*count if raw[:8] in verify_paired.STEP_FILES else 96
            words = src['words'][start:start+38+5*count]
        elif suffix == '.pxburst':
            words = src['receipt'][20+12*count:]
        elif suffix in ('.pxpassive','.pxinput'):
            words = src['receipt'][16:]
        else:
            words = src['events']
    check(count in (1,2,4,8,16) and len(words)==38+5*count, 'analog packet size')
    starts, refs, fines = [], [], []
    fields = {2:starts,3:refs,5:fines}
    for word in words[32:32+5*count]:
        kind, ticks = divmod(word, 1<<61)
        if kind in fields:
            fields[kind].append(ticks)
    check(len(starts)==len(refs)==len(fines)==count, 'reference event count')
    return sha256(raw).hexdigest(), src['table'], list(zip(starts, refs, fines)), pre, simulated


def expected(path, fixture=False):
    digest, table, records, pre, simulated = read_source(path, fixture)
    high, low = struct.unpack_from('<II',b64decode(table['numeric'],validate=True),8040)
    width = high-low
    check(0<=low<high<=255, 'invalid table interval')
    divisor = 1250 if path.suffix.lower()=='.pxedge' else 1
    readings, previous = [], None
    for start, ref, fine in records:
        phase, code = divmod(fine % 4096, 256)
        clipped = max(low,min(code,high))
        fine_units = (ref*16+phase)*width + low-clipped
        point_ps = Fraction(400*fine_units, width)
        group, ps = divmod(point_ps-6400*start, 800*divisor)
        check(group>=pre, 'pretrigger history')
        numerator = ps*width/400
        check(numerator.denominator==1, 'nonintegral TDC remainder')
        point = dict(referenceTicks=ref, referenceGroup=group, divisor=divisor,
                     phase=phase, rawCode=code, clampedCode=clipped,
                     minCode=low, maxCode=high, groupNumerator=int(numerator),
                     groupDenominator=2*divisor*width)
        row = dict(slot=len(readings)+1, point=point, nominalOffsetPS=float(ps))
        if divisor == 1:
            sample, residual = divmod(point_ps-6400*start, 400)
            rem = residual*width/400
            check(rem.denominator==1 and sample//2==group, 'invalid interleaved sample')
            row['pairEstimate'] = dict(sampleFromStart=sample,withinGroup=sample%2,
                                       numerator=int(rem),denominator=width,
                                       nominalResidualPS=float(residual),orderVerified=False)
        if previous is not None:
            check(fine_units>previous, 'non-increasing reference')
            ticks, offset = divmod(fine_units-previous, 16*width)
            row['sincePrevious'] = dict(wholeTicks=ticks,numerator=offset,denominator=16*width)
            row['nominalIntervalNS'] = float(Fraction(2*(fine_units-previous),5*width))
        previous = fine_units
        readings.append(row)
    return dict(source=path.name,sourceSHA256=digest,triggerCard=table['card'],
                version=table['version'],pretriggerGroups=pre,simulated=simulated,
                nominalTickPS=6400,timebaseVerified=False,delayCorrected=False,readings=readings)


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('recording',type=Path)
    p.add_argument('report',type=Path)
    p.add_argument('--fixture',action='store_true',help='expect a fixture-tagged recording')
    args=p.parse_args()
    with args.report.open('rb') as f:
        report=f.read(65537)
    check(len(report)<=65536,'timing JSON too large')
    want=expected(args.recording,args.fixture)
    compare(json.loads(report,object_pairs_hook=unique),want)
    print('Checked',want['triggerCard'],len(want['readings']),'analog references and source digest')
