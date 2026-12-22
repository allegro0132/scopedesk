"""Reconstruct a multi-record internal step from the retained SD200B01 data.

Only reads a recording and, optionally, the signed host's step-audit JSON.
The hardware event remains the origin for every slot. Crossing estimates
do not move samples and are not voltage, bandwidth or skew calibrations.
"""
import argparse
from array import array
from hashlib import sha256
from io import BytesIO
import json
import math
from pathlib import Path
import sys

if __package__:
    from .verify_burst import read_file, SIZES, PRE, require
    from .verify_analog import coefficients, full_width_mv
else:
    from verify_burst import read_file, SIZES, PRE, require
    from verify_analog import coefficients, full_width_mv


WIDTH = 16
PLATEAU = 4096


def unique(items):
    obj = dict(items)
    require(len(obj) == len(items), 'duplicate report field')
    return obj


def compare(actual, expected, key='report'):
    if isinstance(expected, dict):
        require(type(actual) is dict and actual.keys() == expected.keys(), 'wrong fields in '+key)
        for name, value in expected.items():
            compare(actual[name], value, key+'.'+name)
    elif isinstance(expected, list):
        require(type(actual) is list and len(actual) == len(expected), 'wrong count in '+key)
        for i, (x, y) in enumerate(zip(actual, expected)):
            compare(x, y, f'{key}[{i}]')
    elif type(expected) is float:
        require(type(actual) in (int, float) and abs(actual) < 1e15 and
                math.isclose(actual, expected, rel_tol=1e-13, abs_tol=1.e-8), 'wrong '+key)
    else:
        require(type(actual) is type(expected) and actual == expected, 'wrong '+key)


def position(values, level, band):
    """The last confirmed low must precede the first confirmed high."""
    low = next((i for i in reversed(range(len(values))) if values[i] <= level-band), None)
    high = next((i for i, q in enumerate(values) if q >= level+band), None)
    if low is None or high is None or low >= high:
        return None
    for i in range(high, low, -1):
        left, right = values[i-1], values[i]
        if left < level <= right:
            return ((i-1)+(level-left)/(right-left))*WIDTH+(WIDTH-1)/2-PRE
    return None


def measure(words, index, label, rising, scale):
    q = words[index::4]
    require(len(q) > 2*PLATEAU and not len(q) % WIDTH, 'incomplete slot')
    # The file validator has already checked the low six zero bits.
    before = sum(q[:PLATEAU]) / (64*PLATEAU)
    after = sum(q[-PLATEAU:]) / (64*PLATEAU)
    delta = after-before
    sign = 1 if rising else -1
    require(sign*delta >= 64, 'missing internal step on '+label)
    means = [sign*sum(q[i:i+WIDTH])/(64*WIDTH) for i in range(0,len(q),WIDTH)]
    guard = max(3, abs(delta)/20)
    def between(fraction):
        return position(means, sign*(before+fraction*delta), guard)
    half = between(.5)
    trip = position(means, sign*scale['activeCode'], guard)
    left, right = between(.1), between(.9)
    gain = scale['mvPerCode']
    row = dict(column=index, label=label, deltaCodes=delta, equivalentMV=delta*gain,
               residualCodes=delta-scale['predictedMV']/gain, transitionBlockGroups=WIDTH)
    if half is not None:
        row['halfStepMinusReference'] = half
    if trip is not None:
        row['thresholdMinusReference'] = trip
    if left is not None and right is not None and right-left >= 2*WIDTH:
        row['transitionGroups'] = right-left
    return row


def inspect(path):
    path = Path(path)
    require(path.suffix.lower() == '.pxburst' and not path.is_symlink() and path.is_file()
            and path.stat().st_size in SIZES, 'expected one complete .pxburst')
    size = path.stat().st_size
    require(size in SIZES, 'recording length')
    with path.open('rb') as f:
        raw = f.read(size+1)
    require(len(raw) == size, 'recording changed')
    ctx, slots = {}, []
    result = read_file(BytesIO(raw), context=ctx, retain=slots)
    name, version = ctx['name'], ctx['version']
    channel, rising, mv = result['comparatorInput'], result['rising'], result['levelMV']
    span, band = ctx['front']['rangeMV'], ctx['front']['filterMHz']
    scale = coefficients(ctx['data'], channel, rising, version=version, level_mv=mv,
                         range_mv=span, band=band, width_mv=full_width_mv(version,span), step_scale=True)
    require(len(slots) == result['receipt']['fields']['InputRecords'] and ctx['pre'] == PRE and scale['tableSHA256'] == ctx['tableHash'],
            'wrong source or calibration')
    levels = []
    for i, block in enumerate(slots):
        require(sha256(block).hexdigest() == result['summary']['dataSHA256'][i], 'wrong slot body')
        words = array('h')
        words.frombytes(block)
        if sys.byteorder != 'little':
            words.byteswap()
        for column in (2*channel, 2*channel+1):
            levels.append(measure(words,column,name+str(i+1),rising,scale))
    digest = sha256(raw).hexdigest()
    trigger = dict(input=channel,levelMV=mv,rising=rising,divisor=1,
                   requestedBandwidthMHz=band,requestedRangeMV=span)
    report = dict(source=path.name, sourceKind='comparatorBurst', sourceSHA256=digest, version=version,
                  calibrated=False, physicalChannelsVerified=False, timebaseVerified=False, encoding='signed10',
                  analogTrigger=trigger, offsetStepScale=scale, internalSteps=levels, parts=[])
    summary = dict(card=name, registryID=ctx['rid'], version=version, sourceSHA256=digest,
                   tableSHA256=ctx['tableHash'], input=channel, rising=rising, requestedMV=mv,
                   tripMV=scale['highMV' if rising else 'lowMV'], rearmMV=scale['lowMV' if rising else 'highMV'],
                   lowDAC=scale['lowDAC'],highDAC=scale['highDAC'],referenceTicks=result['referenceTicks'],
                   levelPositions=sum('thresholdMinusReference' in row for row in levels),
                   predictedStepMV=scale['predictedMV'],
                   observedStepMV=[row['equivalentMV'] for row in levels],
                   maximumResidualCodes=max(abs(row['residualCodes']) for row in levels),
                   columns=[2*channel,2*channel+1], readings=levels, calibrated=False,
                   physicalChannelsVerified=False,timebaseVerified=False,sharedTrigger=False)
    if version>=254:
        bound=min(40,span//125*5)
        same=[]
        for request in range(-bound,bound+1,5):
            try:
                _,codes=coefficients(ctx['data'], channel, rising, version=version, level_mv=request,
                                     range_mv=span, band=band, width_mv=full_width_mv(version,span))
            except ValueError:
                continue
            if codes==[scale['lowDAC'],scale['highDAC']]:
                same.append(request)
        require(mv in same,'no matching comparator request')
        summary['frontSetting']=dict(rangeMV=span,bandwidthMHz=band,lowDAC=scale['lowDAC'],
                                     highDAC=scale['highDAC'],triggerMV=summary['tripMV'],
                                     rearmMV=summary['rearmMV'],equivalentRequestsMV=same)
    return report, summary


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('file', type=Path)
    parser.add_argument('--report', type=Path, help='compare PXIeHost step-audit output')
    args = parser.parse_args()
    want, info = inspect(args.file)
    if args.report:
        require(not args.report.is_symlink() and args.report.is_file() and
                0 < args.report.stat().st_size <= 65536, 'expected report file')
        with args.report.open('rb') as f:
            raw = f.read(65537)
        require(len(raw) <= 65536,'oversized report')
        compare(json.loads(raw, object_pairs_hook=unique), want)
    print(json.dumps(info, indent=2, sort_keys=True, allow_nan=False))


if __name__ == '__main__':
    main()
