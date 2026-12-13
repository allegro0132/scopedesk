"""Recreate the portable RF examples with test-Desk, then replay them over stdio.

After ScopeDesk/test.sh, use
    python3 ScopeDesk/Tests/rf_examples.py --output build/ScopeDesk/ScopeDesk-RF
to keep a verified copy, or --check DIRECTORY to verify an existing copy.
"""
import argparse
import csv
import hashlib
import json
import math
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from mcp_session import BUILD, Client
from rf_session import suggested


def check_symbols(client, page, root):
    fields = {'evmPercent': 'evm_percent', 'magnitudeErrorPercent': 'magnitudeError_percent',
              'phaseErrorDeg': 'phaseError_deg', 'timeS': 'time_s'}
    exact = ['index', 'decision', 'sourceSample', 'sample', 'idealI', 'idealQ']
    keys = exact + ['i', 'q'] + list(fields)
    with (root / 'Symbols.csv').open() as f:
        symbols = list(csv.DictReader(f))
    assert len(symbols) == 4079
    for start in range(0, len(symbols), 128):
        part = suggested(client, page, 'vsa', offset=start, limit=128, columns=keys)
        assert part['order'] == keys and part['total'] == len(symbols)
        assert len(part['symbols']) == min(128, len(symbols) - start)
        for index, row in enumerate(part['symbols'], start):
            txt = symbols[index]
            assert txt['reliable'] == 'true' and len(row) == len(keys)
            for key, x in zip(keys, row):
                y = float(txt[fields.get(key, key)])
                # The optimized server and debug desktop can round a multiply-add differently.
                if key in exact:
                    assert x == y, (index, key, x, y)
                else:
                    assert math.isclose(x, y, rel_tol=1e-13, abs_tol=1e-13), (index, key, x, y)


def verify(client, root):
    def capture(name):
        return client.call('open', source='file', file=name)

    source = capture('IF.scope')
    ddc = suggested(client, source, 'ddc')
    assert source['count'] == 163840 and ddc['count'] == 40941
    saved = capture('VSA.scope')
    live = suggested(client, ddc, 'vsa')
    reopened = suggested(client, saved, 'vsa')
    for field in ('peakEVM', 'peakMagnitudeError', 'peakPhaseError'):
        # Only the freshly derived frame has a live parent. Both retain the source index.
        peak = live['vsa'][field]
        assert peak.pop('parentSample') == peak['sourceSample']
        assert 'parentSample' not in reopened['vsa'][field]
    summary = reopened['vsa']
    assert live['vsa'] == summary and summary['reliable'] and live['total'] == 4079
    assert abs(summary['frequencyOffsetHz'] - 420) < .01
    assert abs(summary['evmRMSPercent'] - .287) < .001 and abs(summary['merDB'] - 50.84) < .01
    for key, value in json.loads((root / 'VSA.json').read_text())['vsa'].items():
        assert summary[key] == value, (key, value, summary[key])
    check_symbols(client, saved, root)

    trend = suggested(client, capture('ZeroSpan.scope'), 'rf', segmentCount=4096)['trend']
    with (root / 'ZeroSpan.csv').open() as f:
        assert [float(row['power']) for row in csv.DictReader(f)] == trend['power']
    assert len(trend['power']) == 79

    sig = capture('Baseband.sigmf-meta')
    raw = (root / 'Baseband.sigmf-data').read_bytes()
    assert len(raw) == 40941 * 16
    meta = json.loads((root / 'Baseband.sigmf-meta').read_text())['global']
    assert meta['core:datatype'] == 'cf64_le' and meta['core:sha512'] == hashlib.sha512(raw).hexdigest()
    for first in range(0, 40941, 2048):
        n = min(2048, 40941 - first)
        expected = struct.unpack_from(f'<{2 * n}d', raw, 16 * first)
        for frame in (ddc, saved, sig):
            obs = client.call('samples', frameId=frame['frameId'], mode='raw', first=first, count=n)
            assert obs['samples'] == {'I': list(expected[::2]), 'Q': list(expected[1::2])}


def check(root):
    for language in ('en', 'zh-Hans'):
        client = Client('--root', root.resolve(), '--language', language)
        try:
            verify(client, root)
        finally:
            client.close()
    print('RF examples (en and zh-Hans): IF to 40941 exact IQ pairs, 4079 symbols, source positions, '
          'error vectors and 79 zero-span windows passed')


def generate(output=None):
    with tempfile.TemporaryDirectory() as tmp:
        folder = Path(tmp) / 'ScopeDesk-RF'
        subprocess.run([BUILD / 'test-Desk', '--export-rf', folder], check=True)
        for name in ('README.md', 'README.en.md'):
            shutil.copyfile(Path(__file__).with_name('RFExamples') / name, folder / name)
        check(folder)
        if output is not None:
            shutil.copytree(folder, output)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    actions = parser.add_mutually_exclusive_group()
    actions.add_argument('--output', type=Path, help='Keep the examples in a new directory')
    actions.add_argument('--check', type=Path, help='Check an existing directory without generating files')
    args = parser.parse_args()
    if args.check is not None:
        check(args.check)
    else:
        if args.output is not None and args.output.exists():
            parser.error('Choose a new output directory')
        generate(args.output)
