"""Cross-check 4/8/16 local-reference files and reject rehashed metadata changes."""
from hashlib import sha256
from io import BytesIO
import json
from pathlib import Path
import struct
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_full_analog import canonical, HEADER
from tools.verify_manual import read_file
from tools.verify_trigger_list import expected


class NoPage(BytesIO):
    """A corrupt event header must fail before the first waveform page."""
    def read(self, n=-1):
        if self.tell() >= HEADER:
            raise AssertionError('unexpected request for an ADC page')
        return super().read(n)


def check(path, n, *, buffer=False):
    with path.open('rb') as stream:
        report = read_file(stream)
    fields = report['receipt']['fields']
    assert fields['InputTarget'] == fields['InputRecords'] == n
    frames, pages = (60, 45) if buffer else (689, 53)
    assert fields['InputEventBytes'] == 32*n and fields['InputTransfers'] == frames*n+2
    assert fields['InputPages'] == pages*n and fields['InputFrames'] == frames*n
    assert report['summary']['seams'] == (frames-2)*n
    assert len(set(report['summary']['dataSHA256'])) == n
    assert 'round' not in report and report['summary']['splitWindows'] == 2
    triggers = expected(path)
    assert [r[0] for r in triggers] == ['A'+str(i+1) for i in range(n)]
    refs = report['referenceTicks']
    assert min(refs) < 2**53 < max(refs)
    assert [int(row[3]) for row in triggers] == refs
    for i, row in enumerate(triggers):
        assert row[6:9] == ['', '', ''] and row[10:12] == ['', '']
        assert row[4] == str(refs[i]-refs[0])
        if i:
            assert row[5] == str(refs[i]-refs[i-1])
    with path.open('rb') as stream:
        raw = stream.read(HEADER)
    length, = struct.unpack_from('<Q', raw, 8)
    document = json.loads(raw[48:48+length])
    original = document['source']['receipt']
    assert len(original) == 50+7*n
    denied = 0

    def reject(v):
        nonlocal denied
        document['source']['receipt'] = v
        body = canonical(document)
        header = raw[:8]+struct.pack('<Q', len(body))+sha256(body).digest()+body
        assert len(header) < HEADER
        try:
            read_file(NoPage(header.ljust(HEADER, b'\0')))
        except ValueError:
            denied += 1
        else:
            raise AssertionError('altered local event accepted')

    for i in range(len(original)):
        v = original.copy()
        v[i] = (1 << 64)-1
        reject(v)
    for i in range(n):
        pos = 12+2*i
        choices = (original[pos], original[pos]+999, ((2**29//n-4096) << 32) | (original[pos+1] & 0xffffffff))
        for replacement in choices:
            v = original.copy()
            v[pos+1] = replacement
            reject(v)
    if n == 16:
        assert original[8]>>16&0xffff == 0x7fff and original[7]>>46&1
        for idx, bits in ((7,1<<46), (8,0x7fff0000), (8,1<<31), (8,1<<8)):
            v = original.copy()
            v[idx] ^= bits
            reject(v)
        assert original[0] >> 32 == 0x5160b110 and original[10] >> 32 == 0x3fffc
        assert 40000 < original[10] & 0xffffffff < 80000
        for t in (16000, 32213, 80000):
            v = original.copy()
            v[10] = (v[10] & ~0xffffffff) | t
            reject(v)
        for i in range(2, 18):
            v = original.copy()
            v[10] ^= 1 << (32+i)
            reject(v)
    for tag in [0x5160f107, 0x5160f10a, 0x5160f10c, 0x5160e101, 0x5160b104, 0x5160b108, 0x5160b110]:
        if tag == original[0] >> 32:
            continue
        reject([(tag << 32) | (original[0] & 0xffffffff), *original[1:]])
    reject(original[:64])
    reject(original+[0])
    print('Local', n, 'records,', len(triggers), 'exact references,', denied, 'rehashes rejected')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) not in (2, 3) or (len(sys.argv)==3 and sys.argv[2] != '--buffer'):
        raise SystemExit('usage: verify_local_slots.py FILES [--buffer]')
    for depth in (4, 8, 16):
        check(Path(sys.argv[1])/f'local{depth}.pxmanual', depth, buffer=len(sys.argv)==3)
