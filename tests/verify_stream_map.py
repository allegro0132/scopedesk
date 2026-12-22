"""Rebuild ScopeDesk page extrema from retained samples, one page at a time."""
import argparse
import json
from pathlib import Path
import sys

try:
    import numpy as np
except ImportError:
    from array import array
    from collections import Counter
    np = None

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_duo import verify_with_reports
from tools.verify_ring import inspect, require


def verify(path, card, result, fixture=False):
    paired = path.suffix == '.pxduo'
    require(card in ('A','B') and (paired or path.suffix == '.pxstream'), 'recording kind')
    pages = []
    chunk = bytearray()
    units = 1
    if paired:
        manifest = json.loads(path.read_bytes())
        divisor = manifest['divisor']
        grouped = divisor in (750,1250,6250)
        groups = manifest['groupsPerCard']
    else:
        with path.open('rb') as file:
            raw = file.read(16384)
        saved = json.loads(raw[48:48+int.from_bytes(raw[8:16],'little')])
        units = {b'SD200R01':1, b'SD200R02':2, b'SD200R03':16, b'SD200R04':16, b'SD200R05':64, b'SD200R06':256}[raw[:8]]
        divisor = saved['summary'][3] & 0xffffffff
        grouped = divisor in (750,1250,6250) or saved['control'][12]>>32 == 0x02000000|divisor
        groups = saved['stats']['retainedBytes']//8
    lanes = [[0,2],[1,3]] if grouped else [[0],[1],[2],[3]]
    counts = [0,0]
    stride = (1<<28)//8

    def block(part):
        chunk.extend(part)
        require(len(part)==30720,'retained block')
        if len(chunk)<32*30720 and counts[0]+len(chunk)//8<groups:
            return
        start,first_read = counts
        keep = len(chunk)//8
        require(0<keep<=32*3840 and keep%(3840*min(32,units))==0, 'page range')
        bands = []
        if np is None:
            data = array('h',chunk)
            if sys.byteorder!='little':
                data.byteswap()
            for columns in lanes:
                frequencies = Counter()
                for i in columns:
                    frequencies.update(data[i::4])
                require(all(v%64==0 for v in frequencies), 'unaligned map code')
                bands.append(dict(low=min(frequencies)>>6,high=max(frequencies)>>6,
                                  sum=sum((v>>6)*n for v,n in frequencies.items()),
                                  atLowRail=frequencies[-512*64],atHighRail=frequencies[511*64]))
        else:
            data = np.frombuffer(chunk,dtype='<i2').reshape(-1,4)>>6
            for columns in lanes:
                values = data[:,columns]
                bands.append(dict(low=int(values.min()),high=int(values.max()),sum=int(values.sum(dtype=np.int64)),
                                  atLowRail=int(np.count_nonzero(values==-512)),atHighRail=int(np.count_nonzero(values==511))))
        # Four reads replace one block where the ring wraps. A short
        # terminal block can stop before the next wrap.
        # A large transfer backs two or eight 32-window pages. All pages
        # authenticate the same reads, but only one contains the boundary.
        groups_per_read = 3840*units
        lo = start//groups_per_read
        hi = (start+keep+groups_per_read-1)//groups_per_read
        first_read = lo+3*(lo*groups_per_read//stride)
        reads = hi+3*(hi*groups_per_read//stride)-first_read
        pages.append(dict(number=len(pages)+1,firstGroup=start,groups=keep,firstRead=first_read,reads=reads,bands=bands))
        counts[:] = [start+keep,first_read+reads]
        chunk.clear()

    if paired:
        def collect(i, data):
            if 'AB'[i]==card:
                block(data)
        pair, reports = verify_with_reports(path,fixture=fixture,retained_block=collect)
        report = reports['AB'.index(card)]
        stats = pair['cards'][card]
    else:
        report, state, stats = inspect(path,fixture,retained_block=block)
        require(state['StreamDivisor']==divisor,'divider')
    require(report['card']==card and stats['groups']==groups==counts[0] and stats['frames']==counts[1]
            and not chunk and pages and stats['divisor']==divisor, 'card, length or divisor')
    expected = dict(card=card,registryID=report['registryID'],probeVersion=report['probeVersion'],
                    origin=report['origin'],groups=groups,divisor=divisor,frameSHA256=report['sha256'],
                    columns=lanes,samplesPerGroup=len(lanes[0]),stoppedEarly=stats['stoppedEarly'],
                    timebaseVerified=False,sampleOrderVerified=False,physicalChannelsVerified=False,
                    pages=pages,channels=[])
    for i in range(len(lanes)):
        bands = [row['bands'][i] for row in pages]
        indices = range(len(pages))
        expected['channels'].append(dict(
            lowestPage=1+min(indices,key=lambda j:bands[j]['low']),
            highestPage=1+max(indices,key=lambda j:bands[j]['high']),
            widestPage=1+max(indices,key=lambda j:bands[j]['high']-bands[j]['low']),
            railPages=[j+1 for j,b in enumerate(bands) if b['atLowRail'] or b['atHighRail']]))
    require(json.dumps(result,sort_keys=True,allow_nan=False)==json.dumps(expected,sort_keys=True,allow_nan=False),
            'map data or markers changed')
    return dict(card=card,origin=report['origin'],version=report['probeVersion'],frameSHA256=report['sha256'],
                divisor=divisor,groups=groups,columns=lanes,pages=len(pages),lastPageGroups=pages[-1]['groups'],
                boundaryPages=[p['number'] for p in pages if p['firstGroup']//stride != (p['firstGroup']+p['groups']-1)//stride],
                channels=expected['channels'])


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('file',type=Path)
    p.add_argument('card',choices=['A','B'])
    p.add_argument('report',type=Path)
    p.add_argument('--fixture',action='store_true')
    a=p.parse_args()
    print(json.dumps(verify(a.file,a.card,json.loads(a.report.read_bytes()),a.fixture),indent=2))
