"""Pure numeric tests for the four-reference step-audit verifier."""
from array import array
import math
import unittest

from tools.verify_burst_response import PLATEAU, PRE, WIDTH, compare, measure, position, unique


class BurstResponseTest(unittest.TestCase):
    def test_independent_inputs(self):
        for sign in (1, -1):
            # Constant controls prove which two columns were selected.
            lo = array('h', (-3*64, 5*64, -128*64*sign, -128*64*sign))
            hi = array('h', (-3*64, 5*64, 128*64*sign, 128*64*sign))
            n = PLATEAU + WIDTH
            data = lo*n + hi*n
            values = dict(activeCode=sign*32, mvPerCode=.75, predictedMV=sign*192)
            for c in (2,3):
                item = measure(data,c,'A1',sign==1,values)
                self.assertEqual(item['equivalentMV'],sign*192)
                self.assertEqual(item['residualCodes'],0)
                self.assertEqual(item['halfStepMinusReference'],n-.5-PRE)
                self.assertEqual(item['thresholdMinusReference'],n-.5-PRE+WIDTH/8)
                self.assertNotIn('transitionGroups',item)
            for c in (0,1):
                with self.assertRaises(ValueError):
                    measure(data,c,'A1',sign==1,values)
            with self.assertRaises(ValueError):
                measure(data,2,'A1',sign!=1,values)

    def test_ambiguous_or_absent(self):
        for row in ([0,1,2,0],[0,10,0,10],[10,0,10],[8,9,10],[0,4,5,6],[]):
            self.assertIsNone(position(row,5,2))
        # The last crossing before the upper band is confirmed.
        self.assertEqual(position([0,6,4,6,9],5,2),2.5*WIDTH+(WIDTH-1)/2-PRE)

    def test_report_provenance(self):
        want = dict(level=40,measured=[.1],marker=False,channels=[2,3])
        compare(want,want)
        for wrong in [dict(want,level=0),dict(want,level=40.0),dict(want,marker=0),
                      dict(want,measured=[math.nan]),dict(want,measured=[math.inf]),
                      dict(want,measured=[True]),dict(want,measured=[]),
                      dict(want,channels=[0,1]),dict(want,extra=0)]:
            with self.assertRaises(ValueError):
                compare(wrong,want)
        with self.assertRaises(ValueError):
            unique([('reference',1),('reference',1)])


if __name__ == '__main__':
    unittest.main()
