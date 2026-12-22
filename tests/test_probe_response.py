"""Offline response tests. A match never identifies a physical connector."""
from hashlib import sha256
from math import sin,tau
from pathlib import Path
import struct
import tempfile
import unittest

from tools.probe_response import analyze, evaluate


def synth(period_us, cycles=48, glitch=None):
    nominal=round(1000/period_us)
    n=nominal*cycles
    data=bytearray()
    for i in range(n):
        # First active lane rises precisely at a 3840-group boundary.
        phase=(i-3840)%nominal
        polarity=1 if phase<nominal//2 else -1
        noise=(i*7%9)-4
        a=50+polarity*180+noise
        if glitch=='missing' and i//nominal==36:
            a=-130
        if glitch=='clipping':
            a=511 if polarity==1 else -512
        if glitch=='duty':
            a=230 if phase<nominal*0.4 else -130
        if glitch=='drift':
            a=230 if i%(nominal*1.02)<nominal*0.51 else -130
        if glitch=='tail' and i>=n-3*nominal:
            a=-130
        row=(a,42,120-polarity*128+noise,round(220*sin(tau*i/nominal)))
        data.extend(struct.pack('<4h',*(x*64 for x in row)))
    return bytes(data)


def inspect(data,period_us,groups=3840,digest=None):
    size=groups*8
    return analyze((data[i:i+size] for i in range(0,len(data),size)),period_us,len(data)//8,
                   digest if digest is not None else sha256(data).hexdigest())


class TestProbeResponse(unittest.TestCase):
    def test_fractional_period(self):
        # A 1 kHz signal spans exactly 5000 groups every three cycles at
        # 600 ns. Use integer nanoseconds so the fixture never rounds a cycle.
        raw=bytearray()
        for i in range(80_000):
            high=((i-3840)*600)%1_000_000 < 500_000
            a=240 if high else -160
            raw.extend(struct.pack('<4h',a*64,0,-a*64,0))
        result=inspect(raw,0.6)
        self.assertEqual(result,inspect(raw,0.6,173))
        self.assertEqual(result['candidateLanes'],[0,2])
        self.assertEqual(result['nominalPeriodGroups'],5000/3)
        for i in (0,2):
            item=result['lanes'][i]
            self.assertLess(abs(item['nominalHz']-1000),0.02)
            self.assertLess(abs(item['dutyFraction']-0.5),0.001)
            self.assertGreater(item['worstPeriodErrorGroups'],0.6)
            self.assertLess(item['worstPeriodErrorGroups'],0.7)
        for invalid in (True,0.5,0.7,float('nan')):
            with self.assertRaises(ValueError):
                inspect(raw,invalid)
        # A rounded 1667-group generator really is a little slow.
        q=inspect(synth(0.6),0.6)['lanes'][0]
        self.assertAlmostEqual(q['nominalHz'],5_000_000/3/1667,places=9)
        self.assertLess(q['nominalHz'],1000)

    def test_all_rates(self):
        for period in (0.4,1,2,4,5,10):
            with self.subTest(period=period):
                raw=synth(period)
                a=inspect(raw,period)
                self.assertEqual(a,inspect(raw,period,173))
                self.assertEqual(a['candidateLanes'],[0,2])
                low=a['lanes'][1]
                self.assertIsNone(low['nominalHz'])
                self.assertEqual(low['completeCycles'],0)
                self.assertIn('unstable_plateaus',a['lanes'][3]['reasons'])
                for i in (0,2):
                    r=a['lanes'][i]
                    self.assertEqual(r['nominalHz'],1000)
                    self.assertEqual(r['dutyFraction'],0.5)
                    self.assertEqual(r['meanPeriodGroups'],round(1000/period))
                    self.assertGreaterEqual(r['completeCycles'],46)
                    self.assertLessEqual(r['completeCycles'],47)
                    self.assertEqual(r['lastRisingGroup']-r['firstRisingGroup'],r['completeCycles']*(round(1000/period)))

    def test_rejected_shapes(self):
        for fault,why in [('missing','period_out_of_range'),('clipping','possible_clipping'),
                          ('duty','duty_out_of_range'),('drift','period_out_of_range'),
                          ('tail','partial_activity')]:
            with self.subTest(fault=fault):
                result=inspect(synth(2,glitch=fault),2)
                self.assertEqual(result['candidateLanes'],[2])
                self.assertIn(why,result['lanes'][0]['reasons'])
        self.assertEqual(inspect(synth(1,7),1)['candidateLanes'],[])

    def test_corruption(self):
        raw=synth(4)
        for bad in (raw[:-1],bytes([1])+raw[1:],b''):
            with self.assertRaises(ValueError):
                inspect(bad,4)
        with self.assertRaises(ValueError):
            inspect(raw,4,digest='0'*64)
        with self.assertRaises(ValueError):
            inspect(raw,0)
        with self.assertRaises(ValueError):
            analyze([raw[:800]],4,200,'')
        with tempfile.TemporaryDirectory() as folder:
            path=Path(folder)/'v81-session.json'
            path.write_text('{"probeVersion":81,"mode":"finite"}')
            with self.assertRaises(ValueError):
                evaluate(path)

    def test_detached(self):
        f=Path(__file__).resolve().parents[1]/'docs/v81-stream/v81-session.json'
        report=evaluate(f)
        self.assertEqual(set(report['cards']),{'A','B'})
        self.assertFalse(any(report[k] for k in ('calibrated','physicalChannelsVerified','timebaseVerified',
                                                'sourceVerified','synchronized')))
        for card in report['cards'].values():
            self.assertEqual(card['candidateLanes'],[])
            self.assertEqual(card['groups'],1013760)
            for lane in card['lanes']:
                self.assertIn('insufficient_level_separation',lane['reasons'])
                self.assertIsNone(lane['nominalHz'])


if __name__=='__main__':
    unittest.main()

