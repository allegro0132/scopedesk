"""Round trip the signed 8-column export and reject mixed or incomplete records."""
import argparse
from hashlib import sha256
import io
import json
from pathlib import Path
import struct
import subprocess
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.package_paired import TITLE, compare_rows, unique, verify_export, write_package, match


def reject(f, *args):
    try:
        f(*args)
    except ValueError:
        return
    raise AssertionError(f.__name__+' accepted corrupt data')


def row_tests():
    values = [(-512, -1, 0, 511), (511, 510, 1, -512)]
    raw = [struct.pack('<4h', *(x << 6 for x in v)) for v in values]
    row = TITLE+b'0,-512,-1,0,511,511,510,1,-512\n'
    compare_rows(io.BytesIO(row), *raw, 0, 1)
    reject(compare_rows, io.BytesIO(row), *raw[::-1], 0, 1)
    for bad in (row.replace(b'AL3', b'BL3'), row.replace(b'\n0,', b'\n1,'), row[:-1], row+b'\n',
                row.replace(b'-512', b'-513'), row.replace(b'511', b'511.0'), row.replace(b'510,1', b'1,510')):
        reject(compare_rows, io.BytesIO(bad), *raw, 0, 1)
    for bad in (0, 1, 'false', None):
        reject(match, {'skewVerified':bad}, {'skewVerified':False}, 'status')


def run(host, source, folder, fixture, lags):
    def call(*args):
        result = subprocess.run([host, *args], capture_output=True, check=True, timeout=480)
        return json.loads(result.stdout, object_pairs_hook=unique)
    index = call('lanes-export', source, folder)
    info, hashes = verify_export(source, folder, fixture)
    assert json.loads((folder/'index.json').read_bytes(), object_pairs_hook=unique) == index
    assert call('step-audit', source) == dict(index, parts=[])
    original = sha256(source.read_bytes()).hexdigest()
    assert original == index['sourceSHA256']
    # Never touch an existing export, even if it uses a valid schema.
    assert subprocess.run([host,'lanes-export',source,folder],capture_output=True,timeout=90).returncode == 1
    assert sha256((folder/'index.json').read_bytes()).hexdigest() == hashes['index.json']
    if fixture:
        reject(write_package,folder/'bad.zip',source,folder,info,hashes)
        assert not (folder/'bad.zip').exists()
    count = info.get('recordsPerCard', 2)
    assert count in (2, 4, 8, 16)
    if count >= 4:
        assert len(index['paired']['intervals']) == count*(count-1)//2
        assert index['paired']['skewVerified'] is False
        if info.get('fixedOffsets'):
            assert 'internalSteps' not in index and 'offsetStepScale' not in index
            a,b=index['paired']['fixedLevels']
            assert len(a['slots'])==len(b['slots'])==count and 'comparator' in a and 'comparator' not in b
        else:
            assert len(index['internalSteps']) == 2*count and 'fixedLevels' not in index['paired']
    if lags:
        reports = call('lanes-audit',source)
        assert len(reports) == 2*count
        for i, item in enumerate(reports):
            assert item['card'] == 'AB'[i//count] and item['record'] == i%count+1
            assert item['digest'] == info['summaries'][i//count]['dataSHA256'][i%count]
            assert item['digestScope'] == 'retained' and item['lags'] == [-2,-1,0,1,2]
            assert item['pages'] == 22 and item['centerGroups'] == 2639848 and len(item['pairs']) == 6
            assert not any(item[k] for k in ('physicalChannelsVerified','orderVerified','timebaseVerified'))
    assert sha256(source.read_bytes()).hexdigest() == original
    print(f'Joint export: {count*3} CSV parts, {count*2639936*8:,} exact ADC words, sender levels and two reference counters passed')


if __name__ == '__main__':
    p = argparse.ArgumentParser()
    p.add_argument('host', type=Path)
    p.add_argument('file', type=Path)
    p.add_argument('--fixture', action='store_true')
    p.add_argument('--lags', action='store_true')
    args = p.parse_args()
    row_tests()
    with TemporaryDirectory() as directory:
        run(args.host, args.file, Path(directory)/'export', args.fixture, args.lags)
