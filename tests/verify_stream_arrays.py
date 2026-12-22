"""Read the complete NPY arrays with NumPy. Compare against a separate DMA parser."""
from hashlib import sha256
import argparse
import json
from pathlib import Path
import sys

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_duo import verify_with_reports
from tools.verify_ring import inspect, input_start, require
from tools.verify_launch import gated
from tools.verify_stream_levels import read, same


def digest(file):
    h = sha256()
    with file.open('rb') as stream:
        for block in iter(lambda: stream.read(1024*1024), b''):
            h.update(block)
    return h.hexdigest()


def ni_references(paths):
    records = {}
    for filename in paths:
        evidence = json.loads(Path(filename).read_bytes())
        if 'observations' in evidence:
            rows = [run for check in evidence['observations']
                    if check['inputByArrayAndParity'] == [[0,0],[1,1]] for run in check['runs']]
        else:
            rows = evidence['files']
        for row in rows:
            key, value = row['frameSHA256'], row['niArraySHA256']
            require(key not in records and len(value)==2, 'ambiguous NI reference')
            records[key] = value
    return records


def verify(source, folder, *, fixture=False, estimates=False, references=None):
    """Validate hashes, joins, calibration, and all signed samples. Never load objects."""
    require(not folder.is_symlink() and folder.is_dir() and folder.suffix == '.pxadc', 'directory')
    index = folder / 'index.json'
    require(not index.is_symlink() and index.stat().st_size <= 262144, 'index')
    meta = json.loads(index.read_bytes())
    require(meta['format'] == 'SD200A01' and meta['unit'] == 'code' and meta['layout'] == 'candidate02_13'
            and meta['columns'] == [[0, 2], [1, 3]] and meta['dtype'] == '<i2', 'layout')
    require(meta['origin'] == ('fixture' if fixture else 'directDMA') and meta['independentOrigins'] is True
            and meta['firstSample'] == 0 and all(meta[name] is False for name in (
                'calibrated', 'sampleOrderVerified', 'voltageVerified', 'timebaseVerified',
                'physicalChannelsVerified', 'phaseVerified')), 'origin or verification flags')
    paired = source.suffix == '.pxduo'
    require(paired or source.suffix == '.pxstream', 'source')
    cards = meta['cards']
    names = [item['card'] for item in cards]
    require(names == ['A','B'] if paired else names in (['A'],['B']), 'member selection')
    require(sorted(p.name for p in folder.iterdir()) == sorted(['index.json']+[n+'.npy' for n in names]),
            'unexpected or partial output')
    rows, cursors = [], [0]*len(cards)
    for n, card in zip(names,cards):
        path = folder / (n+'.npy')
        require(card['file'] == path.name and not path.is_symlink() and path.is_file(), 'array name')
        require(128 + card['retainedGroups']*8 == path.stat().st_size == card['fileBytes']
                and card['arraySHA256'] == digest(path), 'array digest or length')
        arr = np.load(path, allow_pickle=False, mmap_mode='r')
        require(list(arr.shape) == card['shape'] == [card['retainedGroups']*2,2]
                and arr.dtype.str == '<i2' and arr.flags.c_contiguous and arr.offset == 128, 'NPY header')
        rows.append(arr)

    hashes = [[sha256(),sha256()] for _ in cards]

    def compare(k, block):
        words = np.frombuffer(block, dtype='<i2').reshape(-1, 2)
        end = cursors[k]+len(words)
        require(np.array_equal(rows[k][cursors[k]:end], words >> 6), 'sample order, overlap or signed code')
        if references:
            for col, h in enumerate(hashes[k]):
                # NI returns two flat, left-aligned signed arrays.
                h.update((rows[k][cursors[k]:end,col] << 6).astype('<i2',copy=False).tobytes())
        cursors[k] = end

    if paired:
        pair, reports = verify_with_reports(source,fixture=fixture,retained_block=compare)
        require(meta['duoManifestSHA256'] == pair['manifestSHA256'], 'bypassed duo index')
        facts = [pair['cards'][n] for n in names]
    else:
        r, _, stats = inspect(source,fixture=fixture,retained_block=lambda block:compare(0,block))
        require('duoManifestSHA256' not in meta and 'pairedArm' not in r, 'hidden paired member')
        reports, facts = [r], [stats]
    selected = ['estimates' in c for c in cards]
    require(len(set(selected)) == 1 and (not estimates or selected[0]), 'missing scale')
    levels = read(source,fixture) if selected[0] else None
    report = reports[0]
    gate = report.get('front',{}).get('fields',{})
    edge = None
    if paired:
        launch = pair['index']['timing'].get('start')
        if launch and 'comparatorKey' in launch:
            edge = gated(report)
        start = {'source':'independent'} if not launch else dict(
            source='analogInputEdge' if edge else 'digitalPulse',route=launch['route'],sourceCard=launch['source'])
    else:
        if 'RingFrontEdgeTag' in gate:
            edge = input_start(report)
        start = dict(source='analogInputEdge' if edge else 'local',sourceCard=report['card'])
    if edge is not None:
        start.update(input=edge['channel'],rising=edge['rising'],requestedUV=round(edge['levelMV']*1000))
        if levels is not None:
            start['estimate'] = levels[0]['start']
    require(same(meta['start'],start), 'trigger source, setpoint, or comparator estimate')
    for k, (card, report, stats) in enumerate(zip(cards, reports, facts)):
        require(cursors[k] == len(rows[k]) == stats['groups']*2, 'retained sample count')
        require(meta['probeVersion'] == report['probeVersion'] and card['card'] == report['card']
                and card['frameSHA256'] == report['sha256'] == stats['frameSHA256']
                and card['registryID'] == report['registryID'] and meta['origin'] == report['origin']
                and card.get('front') == report.get('front') and card['referenceSource'] == report['referenceSource'],
                'identity or front-end receipt')
        require(card['settlingGroups'] == 0, 'nonstationary layout')
        require(card['physicalReads'] == stats['frames'] and card['logicalWindows']*3840 == stats['groups']
                and card['stoppedEarly'] == stats['stoppedEarly'] and card['circular'] == ('logicalWindows' in stats)
                and meta['divisor'] == stats['divisor'] and meta['nominalIntervalNS']*5 == stats['divisor']*2,
                'duration or divisor')
        if levels is not None:
            require(same(card['estimates'],levels[k]), 'calibration evidence, scaling or trigger mismatch')
    ni = []
    if references:
        for j, report in enumerate(reports):
            values = [h.hexdigest() for h in hashes[j]]
            require(values == references.get(report['sha256']), 'NI array hash or frame identity')
            ni.append(values)
    return dict(niArraySHA256=ni,origin=meta['origin'],probeVersion=meta['probeVersion'],divisor=meta['divisor'],
                indexSHA256=digest(index),trigger=meta['start']['source'],cards=names,scaled=selected[0],
                linked=paired,adcCodes=sum(cursors)*2,rowsPerInput=cursors,bytes=sum(c['fileBytes'] for c in cards),
                arraySHA256=[c['arraySHA256'] for c in cards],frameSHA256=[r['sha256'] for r in reports],
                logicalWindows=sum(c['logicalWindows'] for c in cards),
                physicalReads=sum(c['physicalReads'] for c in cards),
                rollovers=sum(s.get('slotRollovers',0) for s in facts))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('recording', type=Path)
    parser.add_argument('export', type=Path)
    parser.add_argument('--fixture', action='store_true')
    parser.add_argument('--estimates', action='store_true', help='require table scaling on every card')
    parser.add_argument('--ni', type=Path, action='append',default=[],help='compare both inputs to an NI fetch receipt')
    args = parser.parse_args()
    print(json.dumps(verify(args.recording,args.export,fixture=args.fixture,estimates=args.estimates,
                            references=ni_references(args.ni)),indent=2))
