"""Write a bounded slice of a ScopeDesk .pxadc export as CSV. Standard library only."""
from hashlib import sha256
from pathlib import Path
import argparse
import csv
import json
import math
import struct
import sys


def require(ok, message):
    if not ok:
        raise ValueError(message)


def header(rows):
    # Strict subset used by SD200A01, not a general NPY reader.
    spec = "{'descr': '<i2', 'fortran_order': False, 'shape': (%d, 2), }" % rows
    return b'\x93NUMPY\x01\x00\x76\x00' + spec.encode('ascii').ljust(117) + b'\n'


def read(folder, card, first, count, *, fixture=False, mv=False, nominal=False):
    """Verify every array and return sample indices and two values per row."""
    require(card in ('A','B') and type(first) is int and first >= 0 and type(count) is int
            and 1 <= count <= 1_000_000, 'invalid card, sample index or length')
    root = Path(folder)
    index = root/'index.json'
    require(root.suffix == '.pxadc' and root.is_dir() and not root.is_symlink()
            and index.is_file() and not index.is_symlink() and index.stat().st_size <= 262144, 'invalid directory')
    meta = json.loads(index.read_bytes())
    require(meta['format']=='SD200A01' and meta['dtype']=='<i2' and meta['unit']=='code'
            and meta['columns']==[[0,2],[1,3]] and meta['firstSample']==0 and meta['layout']=='candidate02_13'
            and meta['independentOrigins'] is True and meta['origin']==('fixture' if fixture else 'directDMA')
            and all(meta[k] is False for k in ('timebaseVerified','sampleOrderVerified','physicalChannelsVerified',
                                              'phaseVerified','calibrated','voltageVerified')), 'unexpected export format or origin')
    d = meta['divisor']
    minimum = {15: 289, 20: 285, 25: 285, 30: 285, 40: 285}
    require(type(d) is int and d in (15,20,25,30,40,50,80,100,125,500,750,1250,2500,5000,6250,12500)
            and (d not in minimum or (type(meta.get('probeVersion')) is int and meta['probeVersion'] >= minimum[d]))
            and type(meta['nominalIntervalNS']) is int and meta['nominalIntervalNS']==d*2//5, 'invalid clock')
    names = [m['card'] for m in meta['cards']]
    require(names in (['A'],['B'],['A','B']) and card in names and (d>=500 or len(names)==1) and (len(names)==2)==('duoManifestSHA256' in meta),
            'missing or ambiguous card')
    selected = None
    size = None
    for m in meta['cards']:
        path = root/(m['card']+'.npy')
        n = m['retainedGroups']*2
        require(type(n) is int and first+count <= n and m['shape']==[n,2] and (size is None or size==n)
                and m['file']==path.name and m['settlingGroups']==0 and path.is_file() and not path.is_symlink()
                and m['fileBytes']==128+n*4==path.stat().st_size, 'sample range or array identity')
        size = n
        with path.open('rb') as f:
            prefix = f.read(128)
            require(prefix==header(n), 'unexpected NPY header')
            h = sha256(prefix)
            pos = 0
            window = bytearray()
            for block in iter(lambda:f.read(1024*1024),b''):
                h.update(block)
                end = pos+len(block)
                if m['card']==card and pos < (first+count)*4 and end > first*4:
                    window.extend(block[max(first*4-pos,0):(first+count)*4-pos])
                pos = end
            require(pos==n*4 and h.hexdigest()==m['arraySHA256'], 'array data changed')
        if m['card']==card:
            selected, raw = m, window
    require(selected is not None and len(raw)==count*4, 'missing samples')
    factors = [(1,0),(1,0)]
    if mv:
        scale = selected.get('estimates')
        front = selected.get('front')
        require(scale and front and scale['binding']==front['binding'] and scale['tableSHA256']==front['tableSHA256']
                and scale['frameSHA256']==selected['frameSHA256'] and scale['card']==card
                and scale['registryID']==selected['registryID'] and scale['version']==meta['probeVersion']
                and scale['origin']==meta['origin'] and scale['groups']==selected['retainedGroups']
                and scale['divisor']==d and scale['unit']=='mV-est' and scale['voltageVerified'] is False
                and len(scale['scales'])==2, 'missing or mismatched scale estimates')
        for i, s in enumerate(scale['scales']):
            a, b = s['mvPerCode'], s['zeroMV']
            require(s['columns']==[i,i+2] and s['input']==i and s['offsetDAC']==front['fields']['RingFrontOffset'+str(i)]
                    and math.isfinite(a) and a>0 and math.isfinite(b), 'invalid scale')
            factors[i] = a,b
    suffix = 'mV-est' if mv else 'signed10'
    fields = ['sample'] + (['nominal_time_ns'] if nominal else []) + [
        f'{card}_Pair{pair}D{d}_{suffix}' for pair in ('02','13')]
    require(all(-512 <= v <= 511 for (v,) in struct.iter_unpack('<h', raw)), 'not a signed 10-bit code')

    def rows():
        for j, pair in enumerate(struct.iter_unpack('<hh', raw),first):
            t = [j*meta['nominalIntervalNS']] if nominal else []
            yield [j, *t, *(code*a+b for code,(a,b) in zip(pair,factors))]

    return fields,rows()


if __name__ == '__main__':
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('folder',type=Path)
    ap.add_argument('card',choices=('A','B'))
    ap.add_argument('--first',type=int,default=0,help='zero-based row')
    ap.add_argument('--count',type=int,default=16,help='1 to 1000000')
    ap.add_argument('--mv',action='store_true',help='use scale estimates in the index')
    ap.add_argument('--nominal',action='store_true',help='add nominal time relative to this card')
    ap.add_argument('--fixture',action='store_true',help='accept simulated data only')
    try:
        fields, rows = read(**vars(ap.parse_args()))
        writer = csv.writer(sys.stdout,lineterminator='\n')
        writer.writerow(fields)
        writer.writerows(rows)
    except (KeyError, ValueError, OSError, TypeError, OverflowError, struct.error) as exc:
        sys.exit('Cannot read stream arrays. '+str(exc))
