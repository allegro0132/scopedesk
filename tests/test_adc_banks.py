"""The ADC trim and input coefficients must use the same mode."""
from base64 import b64encode
from hashlib import sha256
import json
from pathlib import Path
import struct
from tempfile import TemporaryDirectory
import unittest

from tools.calibration_integrity import AREAS
from tools.calibration_map import control_keys, layout, LOGICAL_BYTES, trim_cell
from tools.verify_adc_banks import adjustments, compare, inspect


def synthetic():
    image=bytearray(LOGICAL_BYTES)
    for mode in (0,4):
        for i in range(4):
            for f in (90,91,92):
                struct.pack_into('<I',image,trim_cell(mode,f,i),512+mode*(f-89)+i)
    for f,pos,_,_ in control_keys():
        if f==114:
            struct.pack_into('<f',image,pos,1024.)
    for cell in layout():
        k=cell.key
        if k.mode in (0,4) and k.field in (11,12,13):
            value={11:32000,12:2.+k.mode/4,13:k.mode/1024}[k.field]
            struct.pack_into('<I' if k.field==11 else '<f',image,cell.offset,value)
    return bytes(image)


class BankTests(unittest.TestCase):
    def test_cells(self):
        image=synthetic()
        rows=[trim_cell(m,f,a) for f in (90,91,92) for m in (4,0) for a in range(4)]
        self.assertEqual(rows,[s+4*i for s in (18048,18144,18240) for i in range(8)])
        self.assertEqual(adjustments(image,4)[2],[518,522,526])
        self.assertEqual(adjustments(image,0)[3],[515]*3)
        for key in ((False,90,1),(1,90,1),(4,93,1),(4,90,True),(4,90,4),(4,90,-1)):
            with self.assertRaises(ValueError):
                trim_cell(*key)
        self.assertRaises(ValueError,compare,image[:-1])
        for off in rows:
            bad=bytearray(image)
            struct.pack_into('<I',bad,off,1024)
            self.assertRaises(ValueError,compare,bytes(bad))

    def test_single_input_rows(self):
        positions=set()
        for mode,base in [(8,17984),(10,18016),(4,18048),(0,18064)]:
            for field in (90,91,92):
                for core in range(4):
                    pos=trim_cell(mode,field,core)
                    self.assertEqual(pos,base + 96*(field-90) + 4*core)
                    self.assertNotIn(pos,positions)
                    positions.add(pos)
        self.assertEqual(len(positions),48)
        for invalid in (8., 9, 11, "10"):
            self.assertRaises(ValueError,trim_cell,invalid,90,0)

    def test_independent_centers(self):
        image=synthetic()
        summary=compare(image)
        self.assertEqual(summary['adjustmentWordsChanged'],12)
        self.assertEqual([x['primaryADC'] for x in summary['inputs']],[0,2])
        for x in summary['inputs']:
            self.assertEqual(x['frontRows'],72)
            self.assertEqual(x['maxCenterDACDelta'],4)
            self.assertEqual(x['changedBaseline'],72)
            self.assertEqual(x['changedSpan'],72)
        for off,fmt,value in [(388,'<f',0.),(8256,'<I',1<<16),
                              (10176,'<f',float('nan')),(12096,'<f',float('inf'))]:
            bad=bytearray(image)
            struct.pack_into(fmt,bad,off,value)
            self.assertRaises(ValueError,compare,bytes(bad))

    def test_same_version_and_distinct_cards(self):
        raw=synthetic()
        sums=[sum(raw[a.start:a.end])%65536 for a in AREAS]
        record=dict(version=141,pageRestored=True,pciRestored=True,matched=63,failure='none',
                    count=len(raw),offset=4096,changes=8,uniform=0,elapsedUS=1,actual=sums,expected=sums,
                    sha256=sha256(raw).hexdigest(),numeric=b64encode(raw).decode())
        with TemporaryDirectory() as tmp:
            d=Path(tmp)
            a,b=[d/f'v141-{n}-calibration.json' for n in 'AB']
            a.write_text(json.dumps(dict(record,card='A',registryID='0x10')))
            valid=dict(record,card='B',registryID='0x11')
            b.write_text(json.dumps(valid))
            self.assertEqual(set(inspect(d,141)['cards']),set('AB'))
            for change in (dict(card='A'),dict(registryID='0x10'),dict(version=140),
                           dict(sha256='f'*64),dict(pageRestored=False),dict(actual=[0]*6)):
                b.write_text(json.dumps(dict(valid,**change)))
                self.assertRaises(ValueError,inspect,d,141)


if __name__=='__main__':
    unittest.main()
