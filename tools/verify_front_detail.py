"""Recompute the per-column SD200 front-end diagnostic from a table and FIFO check, full-rate archive or stream."""
import argparse
from base64 import b64decode
import json
import math
from pathlib import Path
import stat
import struct
import sys

if __package__:
    from .verify_analog import SUPPORTED_PRESET_VERSION, coefficients, require, trial_band, validate, validate_report
    from .verify_burst_response import compare, unique
else:
    from verify_analog import SUPPORTED_PRESET_VERSION, coefficients, require, trial_band, validate, validate_report
    from verify_burst_response import compare, unique


def read(path):
    st = path.lstat()
    require(stat.S_ISREG(st.st_mode) and 0 < st.st_size <= 1 << 20, 'need a small regular JSON file')
    with path.open('rb') as f:
        body = f.read(st.st_size + 1)
    require(len(body) == st.st_size, 'file changed')
    return json.loads(body, object_pairs_hook=unique)


def summarize(table, report):
    version, name, rid = table['version'], table['card'], table['registryID']
    require(type(version) is int and 90 <= version <= SUPPORTED_PRESET_VERSION and name in ('A','B'), 'invalid version or card')
    require(isinstance(rid,str) and 3 <= len(rid) <= 18 and 0 < int(rid,16) < 1 << 64
            and hex(int(rid,16)) == rid, 'invalid card id')
    require(table.get('pageRestored') is True and table.get('pciRestored') is True, 'restore')
    data = validate(table,name,rid,version)
    truth, _ = validate_report(report,'front-'+name.lower(),data,rid,version)
    ranges = truth.get('rangesMV',[truth.get('rangeMV',1000)]*2)
    bands = truth.get('filtersMHz',[truth.get('filterMHz',trial_band(version))]*2)
    codes = [((x & 1023)^512)-512 for x in struct.unpack('<672I',b64decode(report['payload'],validate=True))]
    channels, cols = [], []
    for i, mask in enumerate(truth['fifoMasks']):
        selected = [j for j in range(4) if mask & (1 << j)]
        args = dict(version=version,range_mv=ranges[i],band=bands[i])
        predicted = coefficients(data,i,True,prediction=True,**args)
        offsets, levels = coefficients(data,i,True,**args)
        sums = truth['signedCodeSums']
        measured = sum(sums[3*i+1][c]-sums[3*i+2][c] for c in selected)/(24*len(selected))
        row = dict(input=i,rangeMV=ranges[i],bandMHz=bands[i],columns=selected,offsetDAC=offsets,
                   lowDAC=levels[0],highDAC=levels[1],predictedStep=predicted,measuredStep=measured)
        if 'compensationCodes' in truth:
            row['compensation'] = truth['compensationCodes'][i]
        channels.append(row)

    for j in range(4):
        frames = []
        for row in range(7):
            samples = codes[96*row+j:96*(row+1):4]
            require(len(samples)==24 and sum(samples)==truth['signedCodeSums'][row][j],'wrong column')
            mean = sum(samples)/24
            frames.append(dict(mean=mean,sum=sum(samples),sumSquares=sum(x*x for x in samples),
                               minimum=min(samples),maximum=max(samples),
                               acRMS=math.sqrt(math.fsum((x-mean)**2 for x in samples)/24)))
        means = [f['mean'] for f in frames]
        steps = [means[k+1]-means[k+2] for k in (0,3)]
        col = dict(column=j,frames=frames,responseCodes=steps,driftCodes=means[6]-means[0],
                   maxBaselineACRMS=max(frames[k]['acRMS'] for k in (0,3,6)))
        for i, channel in enumerate(channels):
            if j in channel['columns']:
                k = 3*(1-i)
                col.update(input=i,errorCodes=steps[i]-channel['predictedStep'],
                           otherPeakCodes=max(abs(means[k+n]-means[k]) for n in (1,2)))
        cols.append(col)
    return dict(version=version,card=name,registryID=rid,tableSHA256=table['sha256'],
                payloadSHA256=report['sha256'],samplesPerFramePerColumn=24,
                physicalChannelsVerified=False,voltageVerified=False,channels=channels,columns=cols)


def stream(path, fixture=False):
    if __package__:
        from . import verify_duo, verify_ring
        from .verify_stream_levels import checked_plan
    else:
        import verify_duo, verify_ring
        from verify_stream_levels import checked_plan
    path = Path(path)
    paired = path.suffix.lower() == '.pxduo'
    if paired:
        _, reports = verify_duo.verify_with_reports(path, fixture=fixture)
    else:
        require(path.suffix.lower() == '.pxstream', 'stream or duo manifest required')
        reports = [verify_ring.inspect(path, fixture)[0]]
    cards = []
    for r in reports:
        plan = checked_plan(path.parent, r, r.get('front'), paired, r, return_plan=True)
        cards.append(summarize(plan['table'], plan['front']))
    require(not paired or [c['card'] for c in cards] == ['A', 'B'], 'wrong front-end order')
    return dict(origin=reports[0]['origin'], cards=cards)


def full_record(path, fixture=False):
    # Use the same bytes for the ADC pages, timing events, front and
    # calibration. Never re-open an unchecked header by path.
    if __package__:
        from .verify_trigger_list import expected
    else:
        from verify_trigger_list import expected
    origin, fronts = {}, []
    expected(path, fixture, origin=origin, fronts=fronts)
    evidence = origin['provenance']
    cards = [summarize(table, report) for table, report in fronts]
    require([(r['card'], r['registryID']) for r in cards] ==
            list(zip(evidence['cards'], evidence['registryIDs'])), 'front card order')
    return dict(origin=evidence['displayOrigin'], cards=cards)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('source',type=Path,help='table JSON, full-rate archive, .pxstream or AB.pxduo')
    p.add_argument('front',type=Path,nargs='?',help='FIFO JSON for a standalone table')
    p.add_argument('--fixture',action='store_true',help='require an explicit fixture tag')
    p.add_argument('--report',type=Path,help='compare PXIeHost front-detail or desk-front-detail output')
    args = p.parse_args()
    if args.front is not None:
        require(not args.fixture, 'fixture option is for archives')
        result = summarize(read(args.source),read(args.front))
    elif args.source.suffix.lower() in ('.pxstream', '.pxduo'):
        result = stream(args.source, args.fixture)
    else:
        result = full_record(args.source, args.fixture)
    if args.report:
        compare(read(args.report),result)
    print(json.dumps(result,indent=2,allow_nan=False))


if __name__=='__main__':
    try:
        main()
    except (ValueError,TypeError,KeyError,AttributeError,OSError,IndexError,OverflowError,struct.error) as exc:
        sys.exit('Front-end diagnostic failed: '+str(exc))
