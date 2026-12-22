"""Check the standalone Stream NPY reader without a device or NumPy."""
from hashlib import sha256
import json
from pathlib import Path
import struct
import tempfile
import unittest

from tools.read_stream_arrays import header, read


class StreamArrays(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name) / "test.pxadc"
        self.root.mkdir()
        array = header(4) + struct.pack("<8h", -512, 511, -1, 0, 12, -30, 123, 44)
        (self.root / "A.npy").write_bytes(array)
        card = dict(file="A.npy", card="A", shape=[4, 2], retainedGroups=2, settlingGroups=0,
                    fileBytes=len(array), arraySHA256=sha256(array).hexdigest())
        self.index = dict(format="SD200A01", dtype="<i2", unit="code", columns=[[0, 2], [1, 3]],
                          firstSample=0, layout="candidate02_13", independentOrigins=True, origin="fixture",
                          timebaseVerified=False, sampleOrderVerified=False, physicalChannelsVerified=False,
                          phaseVerified=False, calibrated=False, voltageVerified=False, cards=[card])

    def load(self, d, version, ns):
        metadata = self.index | dict(probeVersion=version, divisor=d, nominalIntervalNS=ns)
        (self.root / "index.json").write_text(json.dumps(metadata))
        fields, rows = read(self.root, "A", 0, 3, fixture=True, nominal=True)
        return fields, list(rows)

    def test_high_rate_clocks(self):
        for d, version in [(15, 289), (20, 285), (25, 285), (30, 285), (40, 285), (50, 281)]:
            with self.subTest(divisor=d):
                ns = d*2//5
                fields, rows = self.load(d, version, ns)
                self.assertEqual(fields[2:], [f"A_Pair02D{d}_signed10", f"A_Pair13D{d}_signed10"])
                self.assertEqual(rows, [[0, 0, -512, 511], [1, ns, -1, 0], [2, ns*2, 12, -30]])
                with self.assertRaises(ValueError):
                    self.load(d, version, ns+1)
                if d < 50:
                    with self.assertRaises(ValueError):
                        self.load(d, version-1, ns)

    def test_invalid_clock(self):
        for args in [(10, 289, 4), (16, 289, 6), (15, 289, 6.0), (15.0, 289, 6), (15, True, 6)]:
            with self.subTest(args=args), self.assertRaises(ValueError):
                self.load(*args)
