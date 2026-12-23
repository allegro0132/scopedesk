#!/usr/bin/env python3
"""Offline SD200J01–J08 export verification and optional release archive.

Re-decode the saved device packets. Check the CSV text against both sets of
ADC words, including row numbers. Never use the connected cards or host cache.
"""
import argparse
from hashlib import sha256
import io
import json
from math import isclose
from pathlib import Path
import re
import struct
from zipfile import ZipFile, ZIP_DEFLATED

if __package__:
    from .verify_paired import verify, header, HEADER, SIZE, BURST_SIZE, PAIRED_SIZES, STEP_FILES, FIXED_FILES, PRE, require, canonical, validate
    from .verify_analog import coefficients,unpack_sweep,full_width_mv
    from .verify_full_analog import TOTAL
else:
    from verify_paired import verify, header, HEADER, SIZE, BURST_SIZE, PAIRED_SIZES, STEP_FILES, FIXED_FILES, PRE, require, canonical, validate
    from verify_analog import coefficients,unpack_sweep,full_width_mv
    from verify_full_analog import TOTAL


GROUPS = TOTAL // 8
PART = 8 * 120000
TITLE = b'sample,' + b','.join(f'{c}L{i}_signed10'.encode() for c in 'AB' for i in range(4)) + b'\n'


def unique(pairs):
    data = dict(pairs)
    require(len(data) == len(pairs), 'duplicate field')
    return data


def read(path, maximum):
    require(not path.is_symlink() and path.is_file() and path.stat().st_size <= maximum, 'invalid input file')
    with path.open('rb') as fp:
        data = fp.read(maximum + 1)
    require(len(data) <= maximum, 'excess input data')
    return data


def match(value, expected, name):
    if isinstance(expected, dict):
        require(type(value) is dict and value.keys() == expected.keys(), name + ' fields')
        for key, item in expected.items():
            match(value[key], item, name + '.' + key)
    elif isinstance(expected, list):
        require(type(value) is list and len(value) == len(expected), name + ' count')
        for j, item in enumerate(expected):
            match(value[j], item, f'{name}[{j}]')
    elif isinstance(expected, float):
        require(type(value) in (float, int) and isclose(value, expected, abs_tol=1e-7, rel_tol=0), name)
    else:
        require(type(value) is type(expected) and value == expected, name)


def inspect_step(data, slot, lane, scale, rising):
    # Independently find the last low and first high block. Reject repeated
    # crossings, and do not fabricate a rise time for an unresolved edge.
    words = struct.iter_unpack(('<h6x', '<2xh4x', '<4xh2x', '<6xh')[lane], data)
    codes = iter(w >> 6 for w, in words)
    blocks = [sum(group) / 16 for group in zip(*([codes] * 16))]
    a = sum(blocks[:256]) / 256
    b = sum(blocks[-256:]) / 256
    step = b - a
    direction = 1 if rising else -1
    require(step * direction >= 64, 'missing sender step')
    band = max(3., abs(step) / 20)
    if not rising:
        blocks = [-x for x in blocks]

    def crossing(level):
        level *= direction
        last_low = next((j for j in range(len(blocks)-1, -1, -1) if blocks[j] <= level - band), None)
        first_high = next((j for j, v in enumerate(blocks) if v >= level + band), None)
        if last_low is None or first_high is None or last_low >= first_high:
            return None
        j = next(j for j in range(first_high, last_low, -1) if blocks[j-1] < level <= blocks[j])
        t = (level - blocks[j-1]) / (blocks[j] - blocks[j-1])
        return 16 * (j - 1 + t) + 7.5

    mv = scale['mvPerCode']
    result = dict(label=f'AB{slot+1}', column=lane, deltaCodes=step, transitionBlockGroups=16,
                  equivalentMV=step*mv, residualCodes=step-scale['predictedMV']/mv)
    for field, level in (('halfStepMinusReference', (a+b)/2), ('thresholdMinusReference', scale['activeCode'])):
        t = crossing(level)
        if t is not None:
            result[field] = t-PRE
    lo, hi = (crossing(a+f*step) for f in (.1, .9))
    if lo is not None and hi is not None and hi-lo >= 32:
        result['transitionGroups'] = hi-lo
    return result


def metadata(file, raw, info, retained, *, fixed_levels=None):
    fixed = fixed_levels is not None
    count = info.get('recordsPerCard', 2)
    table = header(raw[:HEADER], fixed=fixed, burst=count>=4 and not fixed, input_slots=count if fixed else None)['source']['a']['table']
    version = info['version']
    data = validate(table, 'A', table['registryID'], version)
    channel = int(info['triggerInput'][1])
    rising, level = info['rising'], info['levelMV']
    mv, band = unpack_sweep(info['frontPresets'][0],version)[channel] if version>=127 else (1000,20)
    kinds = 'jointInput' if fixed else 'jointBurst' if count>=4 else 'joint'
    extra = {}
    if fixed:
        selected = fixed_levels[0]
        band = selected.get('bandwidthMHz', [band, band])[channel]
    else:
        scale = coefficients(data, channel, rising, version=version, level_mv=level, range_mv=mv,
                             width_mv=full_width_mv(version,mv),band=band,step_scale=True)
        steps = [inspect_step(retained[s], s, 2*channel+i, scale, rising) for s in range(count) for i in (0, 1)]
        extra.update(internalSteps=steps, offsetStepScale=scale)
    paired = {k: info[k] for k in ('firstGroups', 'referenceTicks', 'intervalDeltaTicks',
                                    'equalSpacing', 'tableSHA256')}
    if count>=4:
        paired.update(intervals=info['intervals'])
    if version>=127:
        paired.update(listenerFront=info['listenerFront'])
    paired.update(cards=['A', 'B'], triggerCard='A', rowOrigin='segment', skewVerified=False,
                  retainedSHA256=[s['dataSHA256'] for s in info['summaries']])
    if fixed:
        paired.update(fixedLevels=fixed_levels)
        if info.get('edgeWaitLimitUS'):
            paired.update(edgeWaitLimitUS=info['edgeWaitLimitUS'],edgePollIntervalUS=info['edgePollIntervalUS'])
        if info.get('holdoffTicks'):
            paired.update(holdoffTicks=info['holdoffTicks'])
    return dict(version=version, source=file.name, sourceKind=kinds+('Fixture' if info['fixture'] else ''),
                sourceSHA256=sha256(raw).hexdigest(), paired=paired, timebaseVerified=False,
                calibrated=False, physicalChannelsVerified=False, encoding='signed10',
                analogTrigger=dict(input=channel, levelMV=level, rising=rising, divisor=1,
                                   requestedRangeMV=mv, requestedBandwidthMHz=band),
                **extra)


def compare_rows(stream, left, right, start, stop):
    require(stream.readline(len(TITLE)+1) == TITLE, 'wrong column names')
    a = struct.iter_unpack('<4h', memoryview(left)[8*start:8*stop])
    b = struct.iter_unpack('<4h', memoryview(right)[8*start:8*stop])
    for row in range(start, stop):
        x, y, z, w = next(a)
        p, q, r, s = next(b)
        expected = b'%d,%d,%d,%d,%d,%d,%d,%d,%d\n' % (
            row, x >> 6, y >> 6, z >> 6, w >> 6, p >> 6, q >> 6, r >> 6, s >> 6)
        if stream.readline(64) != expected:
            raise ValueError(f'wrong sample or ADC column at group {row}')
    require(not stream.read(1), 'extra rows or trailing data')


def index_limit(info):
    # A 16-record pair may carry 32 calibrated slots, 120 intervals
    # and the hashes for 48 CSV parts. Keep the old bound for small files.
    return 262144 if info.get('recordsPerCard',2)>4 else 65536


def verify_export(file, folder, fixture=False):
    require(re.fullmatch(r'[\w.-]+\.pxjoint', file.name) is not None, 'invalid recording name')
    size = file.stat().st_size
    require(size in PAIRED_SIZES, 'invalid paired file size')
    raw = read(file, size)
    retained = []
    fixed_levels = None
    if raw[:8] in FIXED_FILES:
        if __package__:
            from . import verify_joint_input as shared
        else:
            import verify_joint_input as shared
        details = {}
        info = shared.verify(io.BytesIO(raw), fixture, retain=retained, context=details)
        fixed_levels = shared.levels(info, details, retained)
    else:
        info = verify(io.BytesIO(raw), fixture, retain=retained)
    index_data = read(folder/'index.json', index_limit(info))
    index = json.loads(index_data, object_pairs_hook=unique)
    parts = index.pop('parts')
    count = info.get('recordsPerCard', 2)
    require(len(retained) == 2*count and type(parts) is list and len(parts) == 3*count, 'expected three files per segment')
    match(index, metadata(file, raw, info, retained, fixed_levels=fixed_levels), 'paired export')
    hashes = {file.name: sha256(raw).hexdigest(), 'index.json': sha256(index_data).hexdigest()}
    for slot in range(count):
        for j, start in enumerate(range(0, GROUPS, PART)):
            label = f'AB{slot+1}'
            name = f'v{info["version"]}-{label}-{j+1:03d}.csv'
            stop = min(start+PART, GROUPS)
            csv = read(folder/name, 48*1024**2)
            hashes[name] = sha256(csv).hexdigest()
            match(parts[slot*3+j], dict(file=name, label=label, firstGroup=start, groups=stop-start,
                  referenceGroup=info.get('pretriggerGroups',PRE), internalPattern=False, csvSHA256=hashes[name]), name)
            compare_rows(io.BytesIO(csv), retained[slot], retained[slot+count], start, stop)
    require({p.name for p in folder.iterdir()} == set(hashes)-{file.name}, 'unexpected export files')
    return info, hashes


def write_package(output, file, folder, info, hashes):
    require(not info['fixture'], 'synthetic records cannot be released as device data')
    require(output.suffix == '.zip', 'use a new .zip file')
    fixed=info.get('fixedOffsets',False)
    mode='Dual-board Fixed-offset Edge Capture' if fixed else 'Dual-board Internal-step Capture'
    meaning=('paired.fixedLevels estimates voltage using the calibration table for each board. Physical inputs are unverified.' if fixed else
             'internalSteps and offsetStepScale describe the internal offset change on A only.')
    count = info.get('recordsPerCard', 2)
    spans = f'AB1 through AB{count}' if count>=4 else 'AB1 and AB2'
    interval = (f'intervals lists {count*(count-1)//2} trigger intervals. intervalDeltaTicks subtracts the first-to-last interval of A from that of B.'
                if count>=4 else 'intervalDeltaTicks subtracts the inter-segment interval of A from that of B.')
    notes = (
        f'NI SD200 · PXIe-5160 · {mode}\n\n'
        f"Hardware {'rising edge' if info['rising'] else 'falling edge'} on {info['triggerInput']} at {info['levelMV']} mV, "
        f'routed to B over PXI_Trig0. Each board recorded {count} segments with external inputs disconnected.\n'
        f'Each of {spans} has three sequentially numbered CSV chunks. sample is the group index within the segment, '
        f"starting at zero, with reference group {info.get('pretriggerGroups',PRE)}. AL0 through AL3 come from A and BL0 through BL3 from B.\n"
        'All eight columns contain signed 10-bit raw codes. They represent DMA word order across both boards, with physical channel mapping unverified.\n'
        f'Time counts in index.json start independently. {interval} '
        'Boards align to their own reference group. Inter-board delay, absolute timebase and BNC voltages are uncalibrated. '
        f'{meaning}\n'
        'ScopeDesk can open the .pxjoint archive or an individual CSV chunk. '
        'verification.json contains results independently calculated from device data and both calibration tables.\n'
    ).encode()
    extras = {'README.txt': notes, 'verification.json': canonical(info)+b'\n'}
    sums = dict(hashes)
    sums.update({k: sha256(v).hexdigest() for k, v in extras.items()})
    manifest = ''.join(f'{sums[k]}  {k}\n' for k in sorted(sums)).encode()
    with output.open('xb') as writer:
        try:
            with ZipFile(writer, 'w', compression=ZIP_DEFLATED, compresslevel=4) as z:
                for name in hashes:
                    z.write(file if name == file.name else folder/name, name)
                for name, contents in extras.items():
                    z.writestr(name, contents)
                z.writestr('SHA256SUMS', manifest)
            writer.flush()
            with ZipFile(output) as z:
                require(len(z.infolist()) == len(sums)+1 and z.read('SHA256SUMS') == manifest,
                        'invalid package manifest')
                for key, expected in sums.items():
                    require(sha256(z.read(key)).hexdigest() == expected, 'archive mismatch for '+key)
        except BaseException:
            output.unlink()
            raise


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('recording', type=Path)
    cli.add_argument('export', type=Path)
    cli.add_argument('--output', type=Path)
    cli.add_argument('--fixture', action='store_true')
    opts = cli.parse_args()
    info, hashes = verify_export(opts.recording, opts.export, opts.fixture)
    if opts.output:
        write_package(opts.output, opts.recording, opts.export, info, hashes)
    count = info.get('recordsPerCard', 2)
    print(f'Verified {count} x {GROUPS:,} groups, eight signed columns, {count*GROUPS*8:,} ADC words')
    print(json.dumps(info, sort_keys=True))


if __name__ == '__main__':
    main()
