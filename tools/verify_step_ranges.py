"""Check PXIeHost step-ranges from a complete .pxburst or shared stepped .pxjoint.

Positions remain relative to each record's hardware reference. Only
differences of the onboard stimulus use the calibration scale.
"""
import argparse
import json
from pathlib import Path
from io import BytesIO

if __package__:
    from .verify_burst_response import WIDTH, compare, inspect, require, unique
else:
    from verify_burst_response import WIDTH, compare, inspect, require, unique


def span(values):
    valid = [(i, v) for i, v in enumerate(values, 1) if v is not None]
    result = dict(valid=len(valid), missing=[i for i, v in enumerate(values, 1) if v is None])
    if len(valid) > 1:
        # First occurrence wins ties. Report slot numbers starting at 1.
        lo = min(valid, key=lambda pair: pair[1])
        hi = max(valid, key=lambda pair: pair[1])
        result.update(minimum=dict(record=lo[0], value=lo[1]), maximum=dict(record=hi[0], value=hi[1]),
                      spread=hi[1]-lo[1])
    return result


def paired_input(path, fixture):
    if __package__:
        from .package_paired import PAIRED_SIZES, STEP_FILES, read, verify as read_pair, metadata
    else:
        from package_paired import PAIRED_SIZES, STEP_FILES, read, verify as read_pair, metadata
    size = path.stat().st_size
    require(size in PAIRED_SIZES, 'invalid paired step file size')
    data = read(path, size)
    require(len(data) == size and data[:8] in STEP_FILES, 'need shared steps')
    count = STEP_FILES[data[:8]]
    retained = []
    pair = read_pair(BytesIO(data), fixture, retain=retained)
    source = (pair['triggerChoice'] - 1) & 1
    require(len(retained) == 2*count and pair['triggerInput'] == 'A'+str(source) and len(pair['intervals']) == count*(count-1)//2,
            'bad comparator source')
    raw = metadata(path, data, pair, retained)
    steps = raw['internalSteps']
    for row in steps:
        require(row['label'].startswith('AB'), 'bad paired section')
        row['label'] = 'A'+row['label'][2:]
    info = dict(card='A', columns=[2*source, 2*source+1], sourceSHA256=raw['sourceSHA256'],
                tableSHA256=pair['tableSHA256'][0], referenceTicks=pair['referenceTicks'][0],
                requestedMV=pair['levelMV'], input=source, readings=steps,
                predictedStepMV=raw['offsetStepScale']['predictedMV'])
    for k in ('version','rising','calibrated','physicalChannelsVerified','timebaseVerified'):
        info[k] = pair[k]
    intervals = pair['intervals']
    return info, dict(listenerTableSHA256=pair['tableSHA256'][1], fixture=fixture, intervals=intervals,
                      relativeDelayVerified=False,
                      maximumIntervalDifferenceTicks=max(abs(v['ticksA']-v['ticksB']) for v in intervals))


def summarize(path, fixture=False):
    path = Path(path)
    if path.suffix.lower() == '.pxjoint':
        info, shared = paired_input(path, fixture)
    else:
        require(not fixture, 'use --fixture only for shared fixtures')
        _, info = inspect(path)
        shared = None
    n = len(info['referenceTicks'])
    cols = info['columns']
    require(n in (4, 8, 16) and len(info['readings']) == 2*n, 'incomplete observations')
    rows = {col: {} for col in cols}
    for row in info['readings']:
        column = row['column']
        require(column in rows and row['label'] not in rows[column], 'bad step identity')
        rows[column][row['label']] = row
    labels = [info['card']+str(i) for i in range(1, n+1)]
    require(all(set(labels) == set(series) for series in rows.values()), 'mismatched records')
    out = {k: info[k] for k in ('sourceSHA256', 'tableSHA256', 'card', 'version', 'input', 'rising',
                               'predictedStepMV', 'calibrated', 'physicalChannelsVerified', 'timebaseVerified')}
    out.update(records=n, blockGroups=WIDTH, levelMV=info['requestedMV'], columns=[])
    if shared is not None:
        out['paired'] = shared
    elif info['version']>=254:
        out['frontSetting'] = info['frontSetting']
    threshold = 'thresholdMinusReference'
    for col in cols:
        values = {field: span([rows[col][key].get(field) for key in labels])
                  for field in ('equivalentMV', 'residualCodes', threshold, 'halfStepMinusReference', 'transitionGroups')}
        out['columns'].append(dict(column=col, **values))
    diffs = []
    for key in labels:
        a, b = (rows[col][key].get(threshold) for col in cols)
        diffs.append(None if a is None or b is None else b-a)
    out['secondMinusFirstThresholdGroups'] = span(diffs)
    return out


def verify(path, expected):
    require(not path.is_symlink() and path.is_file() and 0 < path.stat().st_size <= 65536, 'bad report file')
    with path.open('rb') as f:
        raw = f.read(65537)
    require(len(raw) <= 65536, 'report too long')
    compare(json.loads(raw, object_pairs_hook=unique), expected)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('file', type=Path)
    parser.add_argument('--report', type=Path, help='PXIeHost step-ranges output')
    parser.add_argument('--fixture', action='store_true', help='require a simulated shared .pxjoint')
    args = parser.parse_args()
    result = summarize(args.file, args.fixture)
    if args.report:
        verify(args.report, result)
    print(json.dumps(result, allow_nan=False, sort_keys=True, indent=2))


if __name__ == '__main__':
    main()
