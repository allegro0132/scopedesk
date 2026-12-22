"""Check a .pxsegments export against its original SD200 full-rate file.

Requires only the Python standard library. Rebuild the DMA digest of every
record and return a bounded slice only after all cards pass. The archive and
array are evidence of integrity, not an assertion of hardware provenance.
"""
import argparse
import csv
from fractions import Fraction
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import stat
import struct
import sys

if __package__:
    from . import verify_levels, verify_paired, verify_saved_windows, verify_trigger_list
    from .verify_reference_time import check, unique
else:
    import verify_levels, verify_paired, verify_saved_windows, verify_trigger_list
    from verify_reference_time import check, unique

GROUPS = verify_saved_windows.GROUPS
SAMPLES = 2 * GROUPS
BLOCK = 32768  # groups
LIMIT = 131072
MASK = int.from_bytes(b'\xc0\xff' * (4*BLOCK), 'little')


def header(count):
    check(type(count) is int and count in (1, 2, 4, 8, 16), 'record count')
    text = "{'descr': '<i2', 'fortran_order': False, 'shape': (%d, %d, 2), }" % (count, SAMPLES)
    return b'\x93NUMPY\x01\x00\x76\x00' + text.encode('ascii').ljust(117) + b'\n'


def physical(samples):
    """Invert two NPY rows per group. Each signed word must fit ten bits."""
    n = len(samples)
    check(0 < n <= 8*BLOCK and n % 8 == 0, 'incomplete pair of samples')
    check(not samples[1::2].translate(None, b'\x00\x01\xfe\xff'), 'ADC code out of range')
    # Low and high bytes separately. Input 1 at even sample precedes
    # input 0 at odd sample in NPY, but follows it on the full-rate bus.
    words = bytearray(samples)
    words[2::8], words[3::8] = samples[4::8], samples[5::8]
    words[4::8], words[5::8] = samples[2::8], samples[3::8]
    # Left align all words. Clear all six low bits of every word, including
    # carry from the previous word. Do not let a high bit cross the last word.
    mask = MASK if n == 8*BLOCK else int.from_bytes(b'\xc0\xff'*(n//2), 'little')
    return ((int.from_bytes(words, 'little') << 6) & mask).to_bytes(n, 'little')


def identity(st):
    check(stat.S_ISREG(st.st_mode), 'regular file required')
    return st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns


def small(path, limit, stamps):
    first = identity(path.lstat())
    check(0 < first[2] <= limit, 'invalid metadata length')
    with path.open('rb') as src:
        check(identity(os.fstat(src.fileno())) == first, 'metadata replaced')
        data = src.read(limit+1)
    check(len(data) == first[2], 'metadata size changed')
    stamps[path] = first
    return data


def fixed_plans(report, context):
    """Recover both fixed front ends. B has no analog comparator."""
    values = []
    for i, name in enumerate('AB'):
        table = context['tables'][i]
        first, second = verify_paired.unpack_sweep(report['frontPresets'][i], report['version'])
        front = (dict(rangeMV=first[0], filterMHz=first[1]) if first == second else
                 dict(rangesMV=[first[0],second[0]], filtersMHz=[first[1],second[1]]))
        check(sha256(table).hexdigest() == report['tableSHA256'][i], 'calibration identity')
        info = dict(name=name, rid=report['registryIDs'][i], origin=context['source']['source'],
                    version=report['version'], data=table, tableHash=report['tableSHA256'][i], front=front)
        cfg = (dict(offsetDAC=report['listenerFront']['offsetDAC'],
                    listenerKey=report['listenerFront'].get('listenerKey', 0)) if i else context['config'])
        values.append(verify_levels.levels(info, cfg))
    return values


def source_plan(path, fixture):
    acquisition, origin, events = {}, {}, []
    rows = verify_trigger_list.expected(path, fixture, origin=origin, event_context=events,
                                        acquisition=acquisition)
    suffix = path.suffix.lower()
    pair = suffix == '.pxjoint'
    windows = verify_saved_windows.from_events(suffix, rows, events)
    meta, ctx = acquisition['report'], acquisition['context']
    fixed = acquisition['header'] in verify_paired.FIXED_FILES
    tables = [e[1] for e in events]
    plans = [None] * len(tables)
    trigger = dict(card=tables[0]['card'])
    if pair:
        hashes = [s['dataSHA256'] for s in meta['summaries']]
        if fixed:
            plans = fixed_plans(meta, ctx)
        check(meta['backplane']=='PXI_Trig0' and meta['triggerInput'] in ('A0','A1'), 'joint reference')
        trigger.update(kind='analogInputEdge' if fixed else 'internalAnalogStep',
                       input=int(meta['triggerInput'][1]), rising=meta['rising'],
                       requestedMV=float(meta['levelMV']), receiverRoute=meta['backplane'])
    else:
        hashes = [meta['dataSHA256'] if suffix=='.pxfast' else meta['summary']['dataSHA256']]
        if suffix in ('.pxmanual', '.pxpassive', '.pxinput'):
            plans = [verify_levels.levels(ctx, meta['receipt'])]
        if suffix in ('.pxreturn', '.pxmanual'):
            trigger.update(kind='local' if suffix=='.pxmanual' else 'localWithOffsetStep')
        elif suffix in ('.pxpassive', '.pxinput'):
            c = plans[0]['comparator']
            trigger.update(kind='analogInputEdge', input=c['input'], rising=c['rising'],
                           requestedMV=float(c['requestedMV']))
        else:
            key = 'comparatorInput' if suffix=='.pxburst' else 'triggerInput'
            trigger.update(kind='internalAnalogStep', input=meta[key], rising=meta['rising'],
                           requestedMV=float(meta['levelMV']))
    n = origin['recordsPerCard']
    check(len(hashes)==len(tables)==len(plans) and all(len(h)==n for h in hashes), 'section count')
    items = []
    for t, plan in zip(tables, plans):
        card = t['card']
        check(card in ('A', 'B'), 'invalid card')
        obj = dict(card=card, registryID=t['registryID'], file=card+'.npy',
                   tableSHA256=t['sha256'], probeVersion=t['version'], fileBytes=128+n*SAMPLES*4,
                   shape=[n,SAMPLES,2])
        if plan:
            check(plan['tableSHA256']==obj['tableSHA256'] and plan['card']==card, 'wrong scale source')
            obj.update(scales=plan['scales'])
            if 'comparator' in plan:
                obj.update(comparator=plan['comparator'])
        items.append(obj)
    want = dict(format='SD200N01', dtype='<i2', unit='code', layout='candidate01_23',
                axes=['record','sample','input'], columns=[[0,1],[2,3]], nominalSamplePS=400,
                sampleOrderVerified=False, physicalChannelsVerified=False, voltageVerified=False,
                phaseVerified=False, calibrated=False, independentOrigins=True, trigger=trigger,
                provenance=origin['provenance'], windows=windows, cards=items)
    return want, rows, hashes


def scan(path, card, hashes, stamps, extract=None):
    """Hash the NPY and compare the reconstructed DMA records separately."""
    stamp = identity(path.lstat())
    n, length, width = card['shape']
    check(width==2 and length==SAMPLES and stamp[2]==card['fileBytes']==128+n*SAMPLES*4 and
          len(hashes)==n, 'array size or shape')
    data = bytearray()
    with path.open('rb') as src:
        check(identity(os.fstat(src.fileno()))==stamp, 'array replaced')
        prefix = src.read(128)
        check(prefix==header(n), 'expected a little-endian signed NPY cube')
        total = sha256(prefix)
        for i in range(n):
            digest = sha256()
            for start in range(0, GROUPS, BLOCK):
                groups = min(BLOCK, GROUPS-start)
                block = src.read(8*groups)
                check(len(block)==8*groups, 'truncated ADC data')
                total.update(block)
                digest.update(physical(block))
                if extract and extract[0]==i:
                    _, left, right = extract
                    a = max(left, 2*start)
                    b = min(right, 2*(start+groups))
                    if a<b:
                        data.extend(block[4*(a-2*start):4*(b-2*start)])
            check(digest.hexdigest()==hashes[i], f"{card['card']} record {i+1} ADC digest")
        check(not src.read(1) and identity(os.fstat(src.fileno()))==stamp, 'changed array')
    stamps[path] = stamp
    return total.hexdigest(), data


def ref_sample(window):
    """Exact reference position measured in nominal candidate sample intervals."""
    first = window['referenceGroup']-window['firstGroup']
    fine = Fraction(window.get('fineNumerator',0),window.get('fineDenominator',1))
    check(0<=first<GROUPS and 0<=fine<1, 'reference geometry')
    return 2*(first+fine)


def verify(recording, folder, *, fixture=False, selection=None):
    """Return checked metadata and any requested slice. Record IDs are 1-based."""
    recording, folder = Path(recording), Path(folder)
    check(folder.suffix=='.pxsegments' and folder.is_dir() and not folder.is_symlink(), 'export directory')
    stamps = {recording:identity(recording.lstat())}
    raw = small(folder/'index.json', LIMIT, stamps)
    got = json.loads(raw, object_pairs_hook=unique)
    csv_bytes = small(folder/'triggers.csv', verify_trigger_list.LIMIT, stamps)
    want, rows, hashes = source_plan(recording, fixture)
    verify_trigger_list.compare(csv_bytes, rows)
    want['triggersSHA256'] = sha256(csv_bytes).hexdigest()
    expected = {'triggers.csv','index.json'} | {c['file'] for c in want['cards']}
    check({p.name for p in folder.iterdir() if p.name!='.DS_Store'}==expected, 'extra or missing file')
    answer = None
    for k, card in enumerate(want['cards']):
        extract = None
        if selection and selection[0]==card['card']:
            _, record, first, count, relative, mv = selection
            check(type(record) is int and 1<=record<=card['shape'][0] and type(first) is int
                  and type(count) is int and 1<=count<=1000000 and type(relative) is type(mv) is bool,
                  'record, sample position or count')
            w = want['windows']['cards'][k]['records'][record-1]
            anchor = ref_sample(w)
            if relative:
                first += math.floor(anchor)
            check(0<=first and first+count<=SAMPLES, 'slice crosses a record boundary')
            check(not mv or 'scales' in card, 'no fixed scale for a changing offset')
            extract = (record-1, first, first+count)
        digest, data = scan(folder/card['file'], card, hashes[k], stamps, extract)
        card['arraySHA256'] = digest
        if extract:
            check(len(data)==4*count, 'missing samples')
            answer = (first, anchor, data, card.get('scales') if mv else None)
    check(selection is None or answer is not None, 'card not in recording')
    check(verify_levels.same(got, want), 'index differs from recording')
    for f, stamp in stamps.items():
        check(identity(f.lstat())==stamp, 'file changed during verification')
    return got, answer


def values(found):
    first, anchor, data, scales = found
    for i, codes in enumerate(struct.iter_unpack('<hh', data), first):
        samples = codes if scales is None else [
            code*scale['mvPerCode']+scale['zeroMV'] for code,scale in zip(codes,scales)]
        yield (i, float((i-anchor)*400), *samples)


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('recording', type=Path)
    p.add_argument('folder', type=Path)
    p.add_argument('--fixture', action='store_true', help='require a fixture-tagged recording')
    p.add_argument('--slice', nargs=4, metavar=('CARD','RECORD','FIRST','COUNT'),
                   help='write CSV for one record (one-based), starting at sample FIRST (zero-based)')
    p.add_argument('--relative', action='store_true', help='FIRST is relative to floor(reference sample)')
    p.add_argument('--mv', action='store_true', help='estimate mV using the recorded fixed offset')
    args=p.parse_args()
    if (args.relative or args.mv) and not args.slice:
        p.error('--relative and --mv require --slice')
    selection=None
    if args.slice:
        card, record, start, count = args.slice
        selection=(card,int(record),int(start),int(count),args.relative,args.mv)
    report, found = verify(args.recording, args.folder, fixture=args.fixture, selection=selection)
    source=report['provenance']['displayOrigin']
    if found is None:
        print(source, report['windows']['fileSHA256'])
        for card in report['cards']:
            print(card['card'], card['shape'][0], 'records,', card['shape'][0]*2*SAMPLES,
                  'codes,', 'fixed estimates' if 'scales' in card else 'raw only')
    else:
        out=csv.writer(sys.stdout, lineterminator='\n')
        tag='mV-est' if args.mv else 'signed10'
        out.writerow(['source','card','record','sample','nominal_ps_from_reference',
                      'pair01_'+tag,'pair23_'+tag])
        for row in values(found):
            out.writerow([source,card,int(record),*row])


if __name__=='__main__':
    try:
        main()
    except (ValueError, OSError, KeyError, IndexError, OverflowError, TypeError, struct.error,
            ZeroDivisionError, RecursionError) as error:
        raise SystemExit('record array verification failed: '+str(error))
