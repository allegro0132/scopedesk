"""Independent audit of the bounded, hardware-reflected loopback reports."""
import unittest

from tools.verify_group_bench import HOLDS, LENGTHS, matrix, verify


def report(points=262144, delay=2500):
    physical = 1 if points >= 2**28 else 2
    spacing = (max(delay*625//4, (points+288)//16)//156250+1)*156250
    if physical == 1:
        spacing += 156250000
    end = dict(switchID=1, controller=2)
    group = dict(complete=True, partial=False, intervalErrorTicks=[0])
    for role, side in enumerate(('source', 'listener'), 1):
        arms = []
        records = []
        for i in range(2//physical):
            order = i+40*role
            t = 10000+2000000*i
            tx = role == 1
            arms.append(dict(ordinal=order, role=role, count=physical, io=0x53ac0000 if tx else 0x53ca0000,
                             armed=order, stopped=order, armedUS=t+(6 if tx else 0), stoppedUS=t+200000,
                             ready=0 if tx else order, readyBytes=0 if tx else 4096, readyUS=0 if tx else t+1,
                             peerOrdinal=i+80 if tx else 0, peerReadyUS=t+1 if tx else 0, peerClosed=order if tx else 0,
                             holdoffTicks=delay*625//4 if tx and physical == 2 else 0,
                             idleChecks=2 if tx else 0, enableRead=0, enabledUS=t+4 if tx else 0,
                             releasedUS=t+200010 if tx else 0, testOnUS=0 if tx else t+10,
                             testOffUS=0 if tx else t+190000, testChecks=0 if tx else 2))
        for j in (0, 1):
            arm = arms[j//physical]
            t = arm['armedUS']
            event = dict(record=j % physical, run=0, missed=0, number=j+1, transfers=1, armedUS=t,
                         observedUS=t+100, readUS=t+200, publishedUS=t+300)
            records.append(dict(event=event, segment=j, ordinal=arm['ordinal'], id=j+1, zero=points/2,
                                begin=2*role, ref=10000000*role+spacing*j, beforeMV=3, afterMV=325))
        counters = dict(received=2, triggers=2, arms=len(arms), overwritten=0, discarded=0,
                        restarts=0, armedUS=200000, gapUS=0)
        group[side] = dict(arms=arms, records=records, counters=counters)
    return dict(input='CH 0', fixture=True, source=dict(end, port=2, registryID=80, serviceID=6),
                listener=dict(end, port=3, registryID=81, serviceID=7), points=points, divider=1,
                holdoffUS=delay, recordsPerGroup=2, requested=1, rising=True, position=500,
                recordsPerArm=physical, splitPair=physical == 1, seconds=1.8, completed=1,
                stopped=False, capacity=2, retained=2, replaced=0, groups=[group])


class GroupBench(unittest.TestCase):
    def test_matrix(self):
        runs = [report(n, h) for n in LENGTHS for h in HOLDS]
        totals = matrix(runs)
        self.assertEqual((totals['trials'], totals['armsPerModule'], totals['recordsPerModule']), (80, 90, 160))
        for bad in (runs[:-1], runs+[runs[0]]):
            with self.assertRaises(ValueError):
                matrix(bad)
        runs[0]['listener']['serviceID'] += 1
        with self.assertRaisesRegex(ValueError, 'rebind'):
            matrix(runs)
        runs[0]['listener']['serviceID'] -= 1
        for name in ('source', 'listener'):
            runs[0]['groups'][0][name]['records'][1]['ref'] += 156250
        with self.assertRaisesRegex(ValueError, 'square period'):
            matrix(runs)

    def test_damage(self):
        for role, field, name in [('source', 'arms', 'holdoffTicks'), ('listener', 'arms', 'testChecks'),
                                  ('source', 'arms', 'peerOrdinal'), ('source', 'arms', 'releasedUS'),
                                  ('listener', 'arms', 'readyBytes'), ('source', 'records', 'afterMV'),
                                  ('source', 'records', 'ref'), ('listener', 'records', 'segment')]:
            d = report()
            d['groups'][0][role][field][-1][name] = 0
            with self.assertRaises(ValueError, msg=name):
                verify(d)

    def test_independent_origins_and_one_tick_tolerance(self):
        d = report()
        g = d['groups'][0]
        g['source']['records'][1]['ref'] += 1
        g['intervalErrorTicks'] = [1]
        self.assertEqual(verify(d)['maxDifferenceTicks'], 1)
        g['source']['records'][1]['ref'] += 1
        g['intervalErrorTicks'] = [2]
        with self.assertRaisesRegex(ValueError, 'REF interval'):
            verify(d)


if __name__ == '__main__':
    unittest.main()
