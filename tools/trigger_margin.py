"""Offline bounds from passive DMA columns during a disconnected bias step.

No trigger or return failure is inferred. These records contain a *forward*
step, not the waveform that caused an earlier receiver to complete on return.
"""
from array import array
from hashlib import sha256
import io
import json
from pathlib import Path
import sys

if __package__:
    from .collect_desk import header, FAST_SIZE
    from .verify_full_analog import verify, PRE, TOTAL
    from .verify_calibration import validate, require
    from .verify_analog import coefficients
else:
    from collect_desk import header, FAST_SIZE
    from verify_full_analog import verify, PRE, TOTAL
    from verify_calibration import validate, require
    from verify_analog import coefficients


def bounds(raw, monitor):
    require(monitor in (0, 1) and len(raw) == TOTAL, 'invalid raw input')
    data = array('h')
    data.frombytes(raw)
    if sys.byteorder == 'big':
        data.byteswap()
    lanes = [data[k::4] for k in (2*monitor, 2*monitor+1)]
    quiet = 4096
    base = [sum(c[:quiet]+c[-quiet:])/(2*quiet*64) for c in lanes]
    low = [min(c)//64 for c in lanes]
    high = [max(c)//64 for c in lanes]
    # Include actual inter-lane offsets in the worst-case excursion. No
    # interleaving assumption, threshold interpolation or smoothing.
    extent = max(high)-min(low)
    deepest = min(lanes[i].index(low[i]*64) for i in range(2) if low[i]==min(low))
    def drop(channel):
        if not 112 <= deepest <= TOTAL//8-4:
            return None
        def mean(begin, end):
            p, q = 4*(begin+deepest), 4*(end+deepest)
            return sum(sum(data[p+k:q+k:4]) for k in (2*channel,2*channel+1))/(128*(end-begin))
        return mean(-4,4)-mean(-112,-48)
    return dict(baselineCodes=base, minCodes=low, maxCodes=high, peakToPeakCodes=extent,
                lowestGroupMinusReference=deepest-PRE, simultaneousDeltaCodes=[drop(0),drop(1)])


def bound_pair(table, version, monitor, span, extent, width_mv=0, band=20):
    calibrated = []
    for rising in (False, True):
        for mv in range(-40, 41, 5):
            pair = coefficients(table, monitor, rising, version=version, range_mv=span,
                                level_mv=mv, step_scale=True, width_mv=width_mv, band=band)
            calibrated.append((pair['highMV']-pair['lowMV'])/pair['mvPerCode'])
    return dict(requestedWidthMV=width_mv, pairs=len(calibrated), minWidthCodes=min(calibrated),
                maxWidthCodes=max(calibrated), marginCodes=min(calibrated)-extent)


def report(file):
    require(file.is_file() and file.stat().st_size==FAST_SIZE,'wrong full-rate file size')
    raw=file.read_bytes()
    pair=[]
    r=verify(io.BytesIO(raw),retain=pair)
    span=r.get('rangeMV',1000)
    require(r['version']>=100 and len(pair)==2, 'requires a measured front-end preset')
    source=header(raw)['source']
    monitor=1-r['triggerInput']
    t=source['table']
    data=validate(t,r['card'],t['registryID'],r['version'])
    traces=[bounds(part,monitor) for part in pair]
    span_codes=max(s['peakToPeakCodes'] for s in traces)
    choices=[bound_pair(data,r['version'],monitor,span,span_codes,mv,r['filterMHz'])
             for mv in ([0,70,80,90] if span==2000 else [0])]
    return dict(fileSHA256=sha256(raw).hexdigest(),version=r['version'],card=r['card'],
                monitoredInput=monitor, stepInput=r['triggerInput'], rangeMV=span,
                rising=r['rising'],activeLevelMV=r['levelMV'],segments=traces,
                widthScreening=choices, measuredReverse=False, externalInput=False)


if __name__=='__main__':
    if len(sys.argv)<=1:
        sys.exit('usage: python3 -B tools/trigger_margin.py A.pxfast [B.pxfast ...]')
    print(json.dumps([report(Path(p)) for p in sys.argv[1:]],allow_nan=False,sort_keys=True,indent=2))
