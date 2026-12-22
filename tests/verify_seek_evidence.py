"""Independent checks of marked DMA seek windows, including rehashed files."""
from copy import deepcopy
from hashlib import sha256
import json
from pathlib import Path
import struct
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_ring import FRAME, HEADER, inspect, wave_at


def check(path, exe, expected):
    report, _, details = inspect(path, fixture=True)
    assert report['stats']['seekWaits'] == expected and details['seekWaits'] == expected
    subprocess.run([exe, '--open-proof', path], check=True, timeout=30)
    return report


def verify(root, exe):
    source = root / 'marked/A.pxstream'
    expected = dict(count=3, firstWindow=1, lastWindow=71, maxPolls=6)
    report = check(source, exe, expected)
    check(root / 'sparse/A.pxstream', exe, dict(expected, count=2, firstWindow=13))
    check(root / 'maximum/A.pxstream', exe, dict(expected, maxPolls=256))
    body = source.read_bytes()[HEADER:]
    assert len(body) == 71 * FRAME
    for i in range(71):
        row = struct.unpack_from('<80I', body, i*FRAME)
        wait = wave_at(row[16:48], row[48:], 1 | (i*240 << 9), 'fixture', ring_version=220)
        assert wait == {0: 2, 12: 6, 70: 2}.get(i)
        if wait:
            for kwargs in ({}, dict(ring_version=219)):
                try:
                    wave_at(row[16:48], row[48:], 1 | (i*240 << 9), 'legacy', **kwargs)
                except ValueError:
                    continue
                raise AssertionError('ring marker accepted outside the current ring format')

    changed = root / 'changed.pxstream'
    rejected = 0

    def reject(data, frames=body):
        nonlocal rejected
        data['sha256'] = sha256(frames).hexdigest()
        encoded = json.dumps(data, sort_keys=True, separators=(',', ':'), allow_nan=False).encode()
        head = b'SD200R01' + struct.pack('<Q', len(encoded)) + sha256(encoded).digest() + encoded
        assert len(head) <= HEADER
        changed.write_bytes(head.ljust(HEADER, b'\0') + frames)
        try:
            inspect(changed, fixture=True)
        except ValueError:
            pass
        else:
            raise AssertionError('accepted forged seek proof')
        proc = subprocess.run([exe, '--open-proof', changed], timeout=30)
        assert proc.returncode == 2, proc.returncode
        rejected += 1

    reject(dict(report, probeVersion=219))
    for field in [None, *expected]:
        trial = deepcopy(report)
        if field:
            del trial['stats']['seekWaits'][field]
        else:
            del trial['stats']['seekWaits']
        reject(trial)
    for key, values in dict(count=(0, 1, 2, 4, 72, True), firstWindow=(0, 2, 13, True),
                            lastWindow=(13, 70, 72), maxPolls=(1, 2, 5, 7, 257), other=(0,)).items():
        for value in values:
            trial = deepcopy(report)
            trial['stats']['seekWaits'][key] = value
            reject(trial)
    for idx, field, value in [(0, 240, 2), (12, 240, 0x8005), (70, 240, 2), (1, 240, 0x8002),
                              (0, 242, 0x53), (12, 244, 0x53), (70, 304, 0x53)] + [
                                  (0, 240, bits) for bits in (0, 1, 257, 0x8000, 0x8001, 0x8101, 0xffff)] + [
                                  (0, 240, (1 << i) | 2) for i in range(9, 15)]:
        raw = bytearray(body)
        struct.pack_into('<H', raw, FRAME*idx+field, value)
        reject(deepcopy(report), raw)
    changed.unlink()
    print('Ring seek receipts: 71 windows, three marked and', rejected, 'rehashes rejected by both readers')


if __name__ == '__main__':
    if len(sys.argv) != 3 or not __debug__:
        sys.exit('usage: python3 tests/verify_seek_evidence.py DIRECTORY CHECK_RING')
    verify(Path(sys.argv[1]), sys.argv[2])
