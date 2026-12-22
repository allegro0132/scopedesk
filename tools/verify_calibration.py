"""Check the fixed, read-only calibration session without opening a device.

Only the two numeric blocks are retained. No factory or identification block
is reconstructed and the matching sums never imply metrological traceability.
"""
import argparse
import base64
import hashlib
import json
import math
from pathlib import Path
import struct
import sys

if __package__:
    from .calibration_map import layout, verify, LOGICAL_BYTES
    from .calibration_integrity import AREAS
    from .verify_native import NativePair
    from .verify_session import check, require
else:
    from calibration_map import layout, verify, LOGICAL_BYTES
    from calibration_integrity import AREAS
    from verify_native import NativePair
    from verify_session import check, require


def fields(data):
    """Decode exactly the fields independently located in the Linux runtime."""
    require(type(data) is bytes and len(data) == LOGICAL_BYTES, 'wrong numeric image')
    keys = list(layout())
    verify(keys)
    formats = {1: '<I', 4: '<i', 7: '<f'}
    return {k.key: struct.unpack_from(formats[k.tag], data, k.offset)[0] for k in keys}


def describe(data):
    values = fields(data)
    result = {}
    for field in sorted({k.field for k in values}):
        items = [x for k, x in values.items() if k.field == field]
        finite = [x for x in items if math.isfinite(x)]
        result[str(field)] = dict(count=len(items), finite=len(finite),
                                  distinct=len(set(finite)), zero=finite.count(0))
    return result


def validate(r, name, rid, version):
    check(r, name, card=name, registryID=rid, failure='none', version=version,
          pciRestored=True, pageRestored=True, matched=63, count=LOGICAL_BYTES)
    for k in ('offset', 'changes', 'uniform', 'elapsedUS', 'matched', 'count', 'version'):
        require(type(r[k]) is int, name + ' invalid ' + k)
    start = r['offset']
    pages = range(start // 4096, (start + LOGICAL_BYTES - 1) // 4096 + 1)
    require((start == 0x500 or 4096 <= start <= 65536 - LOGICAL_BYTES) and start % 4 == 0 and
            r['changes'] == 1 + sum(page != 0 for page in pages) and
            0 <= r['uniform'] <= 63 and (r['uniform'] & 40) == 0 and
            0 < r['elapsedUS'] < 5_000_000, name + ' invalid limits')
    for key in ('expected', 'actual'):
        require(len(r[key]) == 6 and all(type(x) is int and 0 <= x < 65536 for x in r[key]),
                name + ' bad checksum values')
    require(r['expected'] == r['actual'], name + ' mismatched sums')
    data = base64.b64decode(r['numeric'], validate=True)
    require(len(data) == LOGICAL_BYTES and not any(data[:AREAS[3].start]) and
            not any(data[AREAS[3].end:AREAS[5].start]), name + ' unredacted metadata')
    for i in (3, 5):
        area = AREAS[i]
        block = data[area.start:area.end]
        require(len(set(block)) > 1 and sum(block) % 65536 == r['actual'][i],
                name + ' invalid ' + area.name)
    require(hashlib.sha256(data).hexdigest() == r['sha256'], name + ' SHA256')
    return data


def inspect_pair(p, result, through='live'):
    result.update(calibration={}, voltageScaleVerified=False, factoryMetadataExported=False)
    for name,rid in zip('AB', p.ids):
        r = p.read(name + '-calibration')
        require(p.read(name + '-calibration-cache') == r, name + ' cache disagreement')
        data = validate(r, name, rid, p.version)
        extra = dict(CalBase=r['offset'], CalChanges=r['changes'], CalCount=LOGICAL_BYTES,
                     CalReady=1, CalFailure=0, CalMatched=63, CalUniform=r['uniform'], CalRestored=1)
        require(not p.last[name].keys() & extra.keys(), name + ' already read')
        p.last[name] = dict(p.last[name], **extra)
        p.snapshot('calibration-' + name.lower(), aligned=True)
        result['independentSnapshots'] += 1
        result['calibration'][name] = dict(extra, elapsedUS=r['elapsedUS'], sha256=r['sha256'],
                                            numericChecks=[r['actual'][i] for i in (3, 5)],
                                            selectedFields=describe(data))
        if through == name:
            return


def final_checks(p,result):
    for name,rid in zip('AB',p.ids):
        check(p.read(name+'-recheck-both'),name,registryID=rid,card=name,configStatus='0x00000020',
              done=True,pciRestored=True,sequence=3,signature='0x4F68696F',verified=True)
        p.last[name]=dict(p.last[name],Recheck=3)
    for stage in ('both','live'):
        p.snapshot(stage,aligned=True)
        result['independentSnapshots']+=1
    require(p.read('preflight')['chassis']==p.read('host-live'),'preflight changed')
    return result


def verify_offset_stop(root):
    """The first v89 table request stopped before enabling memory decode."""
    p = NativePair(89, Path(root))
    result = p.run()
    r = p.read('A-calibration')
    expected = dict(card='A', registryID=p.ids[0], version=89, failure='offset',
                    count=0, changes=0, elapsedUS=0, pageRestored=False, pciRestored=False,
                    offset=0x500, expected=[0]*6, actual=[0]*6, matched=0, uniform=0)
    require(json.dumps(r, sort_keys=True) == json.dumps(expected, sort_keys=True),
            'unexpected calibration stop')
    extra = dict(CalBase=0x500, CalChanges=0, CalCount=0, CalReady=0,
                 CalFailure=2, CalMatched=0, CalUniform=0, CalRestored=0)
    require(not p.last['A'].keys() & extra.keys(), 'A already inspected')
    p.last['A'] = dict(p.last['A'], **extra)
    p.snapshot('calibration-a', aligned=True)
    for n in 'AB':
        for stage in ('calibration', 'calibration-cache', 'front', 'edge', 'adc-trim', 'capture', 'full'):
            key = n + '-' + stage
            if key != 'A-calibration':
                require(not p.path(key).exists(), key + ' after stop')
    result['independentSnapshots'] += 1
    result.update(stoppedAt='calibration-a', failure='offset', observedOffset=r['offset'],
                  calibrationBytes=0, calibrationPageWrites=0, analogTested=False,
                  calibrationReady=False, pciCommands=[p.last[n]['PCICommand'] for n in 'AB'])
    return result


def verify_binding(root, version=88, through='live'):
    require(version == 88 and through in ('A','B','live'), 'unknown calibration protocol')
    p = NativePair(version, Path(root))
    result = p.run()
    inspect_pair(p, result, through)
    return final_checks(p,result) if through == 'live' else result


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root',type=Path,nargs='?',default=Path('build'))
    parser.add_argument('--version',type=int,default=88)
    parser.add_argument('--through',choices=('A','B','live'),default='live')
    args=parser.parse_args()
    try:
        print(json.dumps(verify_binding(args.root,args.version,args.through),indent=2))
    except (OSError,TypeError,ValueError,KeyError,RuntimeError,IndexError) as err:
        sys.exit(f'Invalid calibration session: {err}')
