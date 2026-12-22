import random
import struct
from fractions import Fraction
import unittest

from tools import read_record_arrays as arrays


class FullRateArrays(unittest.TestCase):
    def test_npy(self):
        for n in (1,2,4,8,16):
            prefix = arrays.header(n)
            self.assertEqual(len(prefix), 128)
            self.assertEqual(prefix[:10], b'\x93NUMPY\x01\x00v\x00')
            self.assertIn(('(%d, 5279872, 2)' % n).encode(), prefix)
            self.assertTrue(prefix.endswith(b' \n'))
        for n in (0, True, 1., 3, 15, 32):
            with self.assertRaises(ValueError):
                arrays.header(n)

    def test_wire(self):
        # Exhaust every signed code and force carry between adjacent words.
        pairs = [(i, -i-1, 511 if i%2 else -512, 0) for i in range(-512,512)]
        rng = random.Random(5160)
        pairs.extend(tuple(rng.randrange(-512,512) for j in range(4))
                     for i in range(arrays.BLOCK-len(pairs)))
        encoded = b''.join(struct.pack('<4h', *group) for group in pairs)
        wire = b''.join(struct.pack('<4h', x<<6,z<<6,y<<6,w<<6) for x,y,z,w in pairs)
        self.assertEqual(arrays.physical(encoded), wire)
        for count in (1,2,37,arrays.BLOCK-1):
            self.assertEqual(arrays.physical(encoded[:8*count]), wire[:8*count])

    def test_bad_samples(self):
        for n in (-32768,-513,512,1023,32767):
            for i in range(4):
                words = [0]*4
                words[i]=n
                with self.assertRaisesRegex(ValueError, 'ADC code'):
                    arrays.physical(struct.pack('<4h', *words))
        for bad in (b'', b'\0'*4, b'\0'*7, bytes(8*(arrays.BLOCK+1))):
            with self.assertRaises(ValueError):
                arrays.physical(bad)

    def test_window_time(self):
        base = (1<<61)+99
        window = dict(referenceGroup=base+1, firstGroup=base, fineNumerator=157, fineDenominator=196)
        ref = arrays.ref_sample(window)
        self.assertEqual(ref, Fraction(353,98))
        block = struct.pack('<4h', -512,511,-1,2)
        x, y = arrays.values((3,ref,block,None))
        self.assertEqual(x, (3,float(-59*Fraction(400,98)),-512,511))
        self.assertEqual(y, (4,float(39*Fraction(400,98)),-1,2))
        mv = list(arrays.values((2,2,block,[dict(mvPerCode=i+1,zeroMV=3) for i in range(2)])))
        self.assertEqual(mv, [(2,0,-509,1025),(3,400,2,7)])
        with self.assertRaises(ValueError):
            arrays.ref_sample(dict(firstGroup=0, referenceGroup=arrays.GROUPS))

    def test_return_endpoint(self):
        from tools.verify_reference_time import virtual_bindings
        endpoint = dict(table=dict(card="B",registryID="0x1c8"), source="directDMA",
                        bindings=["0x111","0x112"])
        self.assertFalse(virtual_bindings(endpoint))
        self.assertTrue(virtual_bindings(endpoint,return_step=True))
        for ids in (None, ["0x111","0x113"], ["0x112","0x111"]):
            self.assertFalse(virtual_bindings(dict(endpoint,bindings=ids),return_step=True))
        boards = dict(source="directDMA", bindings=endpoint["bindings"], b=endpoint,
                      a=dict(table=dict(card="A",registryID="0x1c8")))
        self.assertFalse(virtual_bindings(boards,return_step=True))

    def test_csv_and_boundary(self):
        # A slice may straddle a block or start on an odd sample. The scan
        # must also catch damage in the following record after the slice.
        from pathlib import Path
        from tempfile import TemporaryDirectory
        from unittest.mock import patch
        from hashlib import sha256
        with TemporaryDirectory() as d, patch.object(arrays,'GROUPS',7), \
                patch.object(arrays,'SAMPLES',14), patch.object(arrays,'BLOCK',3), \
                patch.object(arrays,'MASK',int.from_bytes(b'\xc0\xff'*12,'little')):
            path = Path(d)/'B.npy'
            words = struct.pack('<28h',*range(28))
            blob = arrays.header(2)+words*2
            path.write_bytes(blob)
            card = dict(card='B',shape=[2,14,2], fileBytes=len(blob))
            rotated = [4*i+k for i in range(7) for k in (0,2,1,3)]
            expected = sha256(struct.pack('<28h',*(x<<6 for x in rotated))).hexdigest()
            got, part = arrays.scan(path,card,[expected,expected],{},(1,5,14))
            self.assertEqual(got,sha256(blob).hexdigest())
            self.assertEqual(part,words[20:])
            path.write_bytes(blob[:-2]+b'\x01\x00')
            with self.assertRaisesRegex(ValueError,'B record 2'):
                arrays.scan(path,card,[expected,expected],{},(0,1,2))


if __name__ == '__main__':
    unittest.main()
