"""Independent, stdlib-only check of the derived float arrays and metadata."""
import ast
import hashlib
import json
import math
from pathlib import Path
import struct
import sys

root = Path(sys.argv[1])
folder = root / 'corrected.pxalign'
index = json.loads((folder / 'index.json').read_text())
assert index['format'] == 'ScopeDesk group deskew 1'
assert index['hardwarePhaseVerified'] is False and index['timebaseVerified'] is False
assert index['trainingWindows'] == [0, 2] and index['validationWindows'] == [1, 3]
assert index['samples'] == (1 << 22) - 96
assert set(index['files']) == {'P9.02.npy', 'P0.13.npy', 'P7.02.npy'}
samples = []
for name in ['P9.02.npy', 'P0.13.npy', 'P7.02.npy']:
    blob = (folder / name).read_bytes()
    assert index['files'][name] == hashlib.sha256(blob).hexdigest()
    assert blob[:10] == b'\x93NUMPY\x01\x00v\x00'
    assert ast.literal_eval(blob[10:128].decode('ascii')) == {
        'descr': '<f4', 'shape': (index['samples'],), 'fortran_order': False,
    }
    assert len(blob) == 128 + 4 * index['samples']
    samples.append(struct.unpack_from('<2048f', blob, 128 + 4 * (65536 - 1024)))

assert max(samples[0]) > 100
for y in samples[1:]:
    rms = math.sqrt(sum((x - v)**2 for x, v in zip(samples[0], y)) / len(y))
    assert rms < 0.6, rms
print('Group deskew: independent NPY verification, 3 digests and held-out block boundary passed')
selection = root / 'selection.pxalign'
reduced = json.loads((selection / 'index.json').read_text())
assert reduced['starts'] == index['starts'][1:]
assert reduced['lanes'] == [index['lanes'][0], index['lanes'][2]]
assert reduced['files'] == {key: index['files'][key] for key in ['P9.02.npy', 'P7.02.npy']}
for name, digest in reduced['files'].items():
    assert hashlib.sha256((selection / name).read_bytes()).hexdigest() == digest
print('Non-contiguous selection: original source and second listener match the full group')
