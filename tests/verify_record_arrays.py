"""Recompute every ADC word in a full-rate ScopeDesk NPY export with NumPy."""
from hashlib import sha256
from pathlib import Path
import argparse
import json
import sys

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools import read_record_arrays as reader
from tools.verify_lane_order import records
from tools.verify_reference_time import check


def inspect(path, folder, fixture=False):
    index, _ = reader.verify(path, folder, fixture=fixture)
    version, cards, digest, sections = records(path, fixture)
    check(index['windows']['fileSHA256']==digest and index['provenance']['cards']==cards,
          'unexpected provenance')
    depth, rest = divmod(len(sections), len(cards))
    check(not rest and depth in (1,2,4,8,16), 'unexpected record depth')
    result = dict(recording=path.name, fileSHA256=digest, probeVersion=version,
                  source=index['windows']['source'], trigger=index['trigger'], recordsPerCard=depth,
                  arrays=[], codes=0, completeRecords=0, fixedRecords=0)
    for k, name in enumerate(cards):
        meta = index['cards'][k]
        check(meta['card']==name and meta['probeVersion']==version, 'wrong card or version')
        array = np.load(folder/(name+'.npy'), allow_pickle=False, mmap_mode='r')
        check(array.dtype==np.dtype('<i2') and array.shape==(depth,reader.SAMPLES,2)
              and array.flags.c_contiguous and not array.flags.writeable, 'array framing')
        hashes = []
        for j, row in enumerate(array):
            wire = sections[k*depth+j]
            dma = np.frombuffer(wire, dtype='<i2').reshape(reader.GROUPS, 4)
            check(not (dma & 63).any(), 'unaligned input codes')
            # Each lane must match the corresponding column at even or odd indices.
            # Check the complete record. There is no stride across a trigger boundary.
            for lane in range(4):
                channel, parity = divmod(lane, 2)
                check(np.array_equal(row[parity::2,channel], dma[:,lane] >> 6), 'lane mismatch')
            window = index['windows']['cards'][k]['records'][j]
            anchor = reader.ref_sample(window)
            check(0 <= anchor < reader.SAMPLES, 'reference outside record')
            hashes.append(sha256(wire).hexdigest())
            result['codes'] += int(row.size)
            result['completeRecords'] += 1
            result['fixedRecords'] += int('scales' in meta)
        result['arrays'].append(dict(card=name, tableSHA256=meta['tableSHA256'],
                                    arraySHA256=meta['arraySHA256'], physicalSHA256=hashes))
        del array
    return result


if __name__=='__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('recording', type=Path)
    parser.add_argument('folder', type=Path)
    parser.add_argument('--fixture', action='store_true')
    args = parser.parse_args()
    print(json.dumps(inspect(args.recording, args.folder, args.fixture), indent=2, sort_keys=True))
