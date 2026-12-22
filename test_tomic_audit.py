import base64
from hashlib import sha256
import json
import math
from pathlib import Path
import struct
import tempfile
import unittest

from tools import audit_tomic as audit
from tools.calibration_integrity import AREAS
from tools.calibration_map import LOGICAL_BYTES, layout, control_keys


def numbers():
    data = bytearray(LOGICAL_BYTES)
    struct.pack_into('<II', data, 8040, 180, 80)
    for item in layout():
        f, _, m, _, _, _, mv = item.key
        if f in (11,12,13) and m == 4:
            struct.pack_into('<I' if f == 11 else '<f', data, item.offset,
                             {11:32768, 12:mv/1000, 13:0.}[f])
    for f, pos, tag, dims in control_keys():
        value = {114:10000, 7:32767, 1:1.e-9, 10:2000}[f]
        if f == 10 and tag == 1:
            value = 2048 if dims[0x70] == 10280 else 2118
        struct.pack_into('<I' if tag == 1 else '<f', data, pos, value)
    for base in (18048, 18144, 18240):
        struct.pack_into('<4I', data, base, 512,513,511,512)
    return data


def packet(data):
    sums = [sum(data[a.start:a.end]) % 65536 for a in AREAS]
    return dict(expected=sums.copy(), actual=sums, matched=63, uniform=23, count=len(data),
                offset=4096, changes=8, elapsedUS=10, version=89, registryID='0x1c8',
                failure='none', card='A', pciRestored=True, pageRestored=True,
                numeric=base64.b64encode(data).decode(), sha256=sha256(data).hexdigest())


class TomicAuditTests(unittest.TestCase):
    def test_groups(self):
        table = packet(numbers())
        info = audit.inspect(table)
        self.assertEqual(info['issues'], [])
        self.assertEqual(info['distinctFrontRows'], 144)
        self.assertEqual({k:v['checked'] for k,v in info['groups'].items()},
                         dict(front=204, comparator=8, vcap=6, edgeDelay=4, tdc=1, adc=4))
        self.assertNotIn('numeric', json.dumps(info))
        self.assertFalse(info['voltageScaleVerified'])

    def test_report(self):
        valid = packet(numbers())
        for k, v in (('expected', [0]*6), ('sha256', '0'*64), ('pciRestored', 1),
                     ('numeric', '***'), ('offset', 4095), ('pageRestored', False),
                     ('registryID', '0x00'), ('registryID', '0x1' + '0'*16),
                     ('elapsedUS', 0), ('version', True), ('card','C'), ('other', 1)):
            with self.subTest(k=k, v=v), self.assertRaises(ValueError):
                audit.inspect(dict(valid, **{k:v}))
        data = numbers()
        data[5] = 1
        with self.assertRaises(ValueError):
            audit.inspect(packet(data))

    def test_changed_values_inside_valid_container(self):
        clean = numbers()
        cases = [
            (8044, 'I', 59, 'tdc', 1), (8040, 'I', 80, 'tdc', 1),
            (8040, 'I', 201, 'tdc', 1), (8040, 'I', 256, 'tdc', 1),
            (8048, 'f', math.inf, 'edgeDelay', 1), (692+20, 'I', 65536, 'vcap', 1),
            (18240+12, 'I', 1024, 'adc', 1), (18144+4, 'I', 0xffffffff, 'adc', 1),
            (8128, 'I', 1536, 'comparator', 1), (8128+4, 'I', 2561, 'comparator', 1),
            (8192+32+12, 'f', math.nan, 'comparator', 1),
            (388+8*4, 'f', -1., 'front', 6), (388+38*4, 'f', math.inf, 'front', 6),
            (16656+4*24*11, 'f', .006, 'front', 2),
            (10176+4*24*16, 'f', .049, 'front', 1),
            (15336+4*24*11, 'f', .076, 'front', 2),
            (15336+4*24*11, 'f', math.nan, 'front', 2),
        ]
        for pos, fmt, value, group, n in cases:
            with self.subTest(pos=pos, value=value):
                test = clean.copy()
                struct.pack_into('<'+fmt, test, pos, value)
                info = audit.inspect(packet(test))
                self.assertEqual(info['groups'][group]['flagged'], n)
                self.assertTrue(info['flagged'])
                self.assertEqual({e['group'] for e in info['issues']}, {group})

    def test_internal_reference_ignored(self):
        data = numbers()
        struct.pack_into('<f', data, 388+4*(8+4), math.nan)
        struct.pack_into('<f', data, 10176+4*(24*16+4), math.nan)
        self.assertFalse(audit.inspect(packet(data))['flagged'])

    def test_rounding(self):
        # Falling midpoint correction before conversion of the stored slope
        # to float32 can be either 69 or 70 at this exact representable value.
        self.assertEqual(audit.comparator(1536+69, 2000., False), [])
        self.assertEqual(audit.comparator(2560+70, 2000., False), [])
        self.assertEqual(audit.comparator(1536+68, 2000., False), ['managerMidpoint'])
        self.assertEqual(audit.comparator(2560+71, 2000., False), ['managerMidpoint'])
        self.assertEqual(audit.comparator(2560, 2640., True), [])
        self.assertEqual(audit.comparator(1536, 1., True), ['previewGuard'])
        for v in (0., 2.**-149, 2.**-126, 1., -1., (2-2.**-23)*2.**127):
            a,b = audit.f32_interval(v)
            self.assertLess(a,v)
            self.assertGreater(b,v)
        residual = struct.unpack('<f', struct.pack('<f', .1))[0]
        self.assertGreater(residual, .1)
        self.assertEqual(audit.front(32768,1.,residual,10000.,1000), [])

    def test_json_transport(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/'t.json'
            for raw in (b'{"x":0,"x":1}', b'{"x":NaN}', b' '*audit.MAX_BYTES + b'0'):
                path.write_bytes(raw)
                with self.assertRaises(ValueError):
                    audit.read(path)
            inp = packet(numbers())
            path.write_text(json.dumps(inp))
            self.assertEqual(audit.read(path),inp)

