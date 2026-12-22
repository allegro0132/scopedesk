"""Match the command-line timing report with independent Python decoding."""
import argparse
import json
from pathlib import Path
from shutil import copyfile
import subprocess
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_stream_budget import measure, distribution, project, summarize


def compare(host, path, fixture):
    result = measure(path, fixture)
    actual = json.loads(subprocess.check_output([host, 'stream-budget', path], timeout=360))
    assert len(actual) == len(result)
    for a, b in zip(actual, result):
        assert a == b, (path, {k:(a.get(k),b.get(k)) for k in a.keys()|b.keys() if a.get(k) != b.get(k)})
        assert (not fixture and not b['paired'] and not b['circular'] and not b['stoppedEarly']) or not b['projections']
        assert b['peakOutstanding'] >= 1 and b['master']['count'] == b['frames']
        parts = ['beforeCursor', 'cursorRead', 'afterCursor', 'fetch']
        assert sum(b[k]['totalUS'] for k in parts) == b['lastEndUS']
        if b['logicalWindows'] > 1:
            assert b['blockInterval']['count'] == b['logicalWindows']-1
            assert b['blockInterval']['totalUS'] == b['lastEndUS']-b['firstEndUS']
    return result


def denied(host, path):
    run = subprocess.run([host, 'stream-budget', path], capture_output=True, timeout=60)
    assert run.returncode > 0 and not run.stdout, (path,run.returncode)
    try:
        measure(path, True)
    except (ValueError, OSError):
        return
    raise AssertionError('invalid input accepted '+str(path))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('host', type=Path)
    parser.add_argument('files', type=Path, nargs='+')
    parser.add_argument('--fixtures', action='store_true')
    parser.add_argument('--output', type=Path)
    args = parser.parse_args()
    assert distribution([3,2,4,4], 2) == dict(count=4, totalUS=13, medianUS=3, p95US=4, peakUS=4, peakWindow=4)
    assert distribution(list(range(21)))['p95US'] == 19
    assert project(1, 2000, 1302000, 651)[1]['remainingUS'] == -2826000
    assert project(1, 2000, 651*1500+1, 651)[0]['estimatedEndUS'] == 1955002
    one = summarize([(0,0,2100,2700,1800,1900,39040,111)],
                    dict(requestedSeconds=1, frames=1, retainedBytes=30720, firstEndUS=2700, lastEndUS=2700,
                         peakOutstanding=1, totalMasterUS=111, maxMasterUS=111, stoppedEarly=True, frameSHA256='a'),
                    origin='fixture', card='A', registry='0x111', version=137)
    assert all(k not in one for k in ('blockInterval','payloadBytesPerSecond','excessElapsedNS')) and not one['projections']
    if args.fixtures:
        assert len(args.files) == 2
        root, duo = args.files
        streams = ('quick','valid','held-5','sweep-1','changes-4','changes-12','rate750-3')
        pairs = ('time4','time10','time16','time20','time45','time180','time900','front','brief','complete','stop')
        files = [root/f/'A.pxstream' for f in streams] + [duo/f/'AB.pxduo' for f in pairs]
        with TemporaryDirectory() as directory:
            corrupt = Path(directory)/'A.pxstream'
            copyfile(files[1], corrupt)
            with corrupt.open('r+b') as f:
                f.seek(16384+8)
                x = f.read(1)
                f.seek(-1, 1)
                f.write(bytes([x[0]^1]))
            denied(args.host, corrupt)
            denied(args.host, files[-1].parent/'A.pxstream')
            bad = Path(directory)/'AB.pxduo'
            for c in 'AB':
                copyfile(files[-1].parent/f'{c}.pxstream', bad.parent/f'{c}.pxstream')
            bad.write_bytes(files[-1].read_bytes()+b' ')
            denied(args.host, bad)
    else:
        files = args.files
    rows = [row for f in files for row in compare(args.host, f, args.fixtures)]
    if args.fixtures:
        assert rows[0]['payloadBytesPerSecond'] == 20_000_000 and rows[0]['excessElapsedNS'] == 0
        assert any(x['circular'] for x in rows) and any(x['paired'] for x in rows)
    if args.output:
        with args.output.open('x') as handle:
            json.dump(rows, handle, indent=2, sort_keys=True)
            handle.write('\n')
    print('Transfer timing:', len(files), 'files,', len(rows), 'cards,', sum(r['frames'] for r in rows),
          'reads,', sum(r['logicalWindows'] for r in rows), 'retained blocks')


if __name__ == '__main__':
    main()
