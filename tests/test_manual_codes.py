"""Require consistent amplitude and column assignments in each full-rate slot."""
from copy import deepcopy
import json
from pathlib import Path
import unittest
from unittest.mock import patch

from tools import verify_manual_codes as manual


class PositionTests(unittest.TestCase):
    def setUp(self):
        proof=Path(__file__).parents[1]/'docs/v133-positions.json'
        self.recorded=json.loads(proof.read_bytes())

    def check_result(self, card, samples):
        deltas=self.recorded[card]['predictedDeltaCodes']
        with patch.object(manual,'predicted',side_effect=deltas):
            return manual.compare(samples,b'')

    def test_full_rate(self):
        for card,report in self.recorded.items():
            self.assertEqual(self.check_result(card,report['runs']),report)
            self.assertTrue(report['consistent'])
            self.assertEqual([c['internalInput'] for c in report['lanes']],[0,0,1,1])
            for field in ('voltageVerified','physicalChannelsVerified','sampleOrderVerified'):
                self.assertFalse(report[field])

    def test_disagreeing_slots(self):
        for card,report in self.recorded.items():
            for slot in range(2):
                for changed in range(4):
                    samples=deepcopy(report['runs'])
                    row=samples[changed]['slots'][slot]['lanes'][0]
                    row['atMinRail']=1
                    self.assertFalse(self.check_result(card,samples)['consistent'])
                # A second layout can be valid on its own. It cannot be
                # combined with the first slot in a single full-rate pair.
                samples=deepcopy(report['runs'])
                for run in samples:
                    rows=run['slots'][slot]['lanes']
                    rows[1],rows[2]=rows[2],rows[1]
                    for i,row in enumerate(rows):
                        row['column']=i
                result=self.check_result(card,samples)
                self.assertTrue(all(s['consistent'] for s in result['slotChecks']))
                self.assertFalse(result['consistent'])

    def test_predecessor(self):
        for card,report in self.recorded.items():
            for field,bad in [('filterMHz',300),('rangeMV',20),('round',3),
                              ('tableSHA256','a'*64),('offsets',[31000,31000])]:
                samples=deepcopy(report['runs'])
                samples[1][field]=bad
                with self.assertRaises(ValueError):
                    self.check_result(card,samples)


if __name__=='__main__':
    unittest.main()
