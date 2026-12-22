"""Counter and TDC boundary checks for the saved-window verifier."""
import unittest
from tools.verify_saved_windows import GROUPS, track


class SavedWindows(unittest.TestCase):
    @staticmethod
    def two(start, gap, left, right):
        def segment(o, code):
            anchor=o+200000
            return o, anchor, ((anchor-19)<<12)+code
        return track([segment(start, left),segment(start+gap, right)],
                     'A', False, 1280000, 0, 175, 75)

    def test_local_zero_keeps_borrowed_tick_and_clamps_both_limits(self):
        # One conversion just below a group boundary and one exactly on it.
        a=self.two(14,400000,255,0)
        b=self.two((1<<49)-700000,400000,175,75)
        self.assertEqual(a,b)
        first,second=a['records']
        self.assertEqual((first['fineNumerator'],first['fineDenominator']),(100,200))
        self.assertEqual((second['fineNumerator'],second['fineDenominator']),(0,200))
        self.assertEqual(first['firstGroup'],0)
        self.assertNotIn('gapBeforeGroups',first)
        self.assertEqual(second['firstGroup'],8*400000+1)
        self.assertEqual(second['gapBeforeGroups'],8*400000+1-GROUPS)
        self.assertEqual(a['spanGroups'],a['savedGroups']+a['unsavedGroups'])

    def test_coarse_clock_above_double_precision(self):
        t=(1<<61)-1200000
        events=[(t,t+250000,None),(t+410003,t+660003,None)]
        a=track(events,'B',True,1979952,0,175,75)
        self.assertEqual(a['unsavedGroups'],410003*8-GROUPS)
        self.assertEqual(a['records'][1]['referenceGroup'],410003*8+1979952)
        self.assertEqual(a['records'][1]['section'],'AB2')
        for row in a['records']:
            self.assertNotIn('fineNumerator',row)
            self.assertNotIn('fineDenominator',row)

    def test_all_fine_codes_against_half_sample_boundary(self):
        for phase in range(16):
            for value in range(256):
                second=self.two(15,400000,75,(phase<<8)|value)['records'][1]
                unit=200*(second['firstGroup']-3200000)+second['fineNumerator']
                self.assertEqual(unit,100*phase-min(100,max(0,value-75)))

    def test_missing_invalid_or_overlapping_slices(self):
        for rows in ([],[(10,9,None)],[(10,130,None)],
                     [(10,160010,None),(200000,360000,None)]):
            with self.assertRaises(ValueError):
                track(rows,'A',False,1280000,0,175,75)

    def test_one_window(self):
        report=track([(235,200235,None)],'B',False,1280000,0,152,81)
        self.assertEqual(report['unsavedGroups'],0)
        self.assertEqual(report['spanGroups'],GROUPS)
        self.assertEqual(report['records'][0],dict(section='B1',firstGroup=0,
                         referenceGroup=1280000,endGroupExclusive=GROUPS))


if __name__=='__main__':
    unittest.main()
