"""Verify full-rate group tone export with an independent quadrature check."""
import ast
import cmath
import hashlib
import json
import math
from pathlib import Path
import struct
import sys

root = Path(sys.argv[1]) / "three" / "tone.pxalign"
index = json.loads((root / "index.json").read_text())
assert index["format"] == "ScopeDesk group tone 1"
assert not index["wholeCyclesResolved"] and not index["hardwarePhaseVerified"]
assert not index["timebaseVerified"] and not index["physicalChannelsVerified"]
assert index["guardSamplesPerEnd"] == 768 and index["samplesPerWindow"] == 1048576
assert index["samples"] == 5279872 - 2 * 768 and index["segment"] == 2
assert index["trainingWindows"] == [0, 2] and index["validationWindows"] == [1, 3]
assert len(set(index["sourceDataSHA256"])) == 3 and len(index["referenceTicks"]) == 3
names = ["P9.01.npy", "P0.23.npy", "P7.23.npy"]
assert set(index["files"]) == set(names)
# Deliberately use another block, away from all four estimation windows.
first = 65536 - 8192
n = 16384
omega = 2 * math.pi * 99.997e6 / 2.5e9
osc = [cmath.exp(-1j * omega * i) for i in range(n)]
basis = [math.sin(math.pi * i / n) ** 2 * value for i, value in enumerate(osc)]


def estimate(values, step, offset):
    return sum(values[i] * basis[i] for i in range(offset, n, step)) * (4 * step / n)


phasors = []
for lane, name, delay in zip(index["lanes"], names, [0, 950, -1450]):
    tone = lane["tone"]
    assert abs(tone["delayPS"] - delay) < 0.3
    assert abs(tone["phaseLagDegrees"] - 360 * 99.997e6 * delay * 1e-12) < 0.01
    assert [item["window"] for item in tone["validationChecks"]] == [1, 3]
    blob = (root / name).read_bytes()
    assert hashlib.sha256(blob).hexdigest() == index["files"][name]
    assert blob[:10] == b"\x93NUMPY\x01\x00v\x00"
    assert len(blob) == 128 + 4 * index["samples"]
    assert ast.literal_eval(blob[10:128].decode("ascii")) == {
        "descr": "<f4", "shape": (index["samples"],), "fortran_order": False,
    }
    data = struct.unpack_from(f"<{n}f", blob, 128 + 4 * first)
    even, odd = (estimate(data, 2, offset) for offset in [0, 1])
    assert abs(odd / even - 1) < 0.001
    z = estimate(data, 1, 0)
    assert abs(abs(z) - 146) < 0.1
    phasors.append(z)

for value in phasors[1:]:
    offset_ps = cmath.phase(value / phasors[0]) * 400 / omega
    assert abs(offset_ps) < 0.5, offset_ps
print("Independent group tone: NPY hashes, clock metadata, ADC gain, phase and unseen page boundary passed")
