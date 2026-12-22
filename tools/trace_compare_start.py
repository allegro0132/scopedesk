"""Tomic analog comparator to the DSF start input on a virtual PXIe-5160.

Exercise NI's channel and level writers, clock gate, crosspoint, timing and
state latches. The harness supplies the controller states and the order of
the independent settings. No propagation or physical timing is assumed.
"""
import json
from pathlib import Path
import sys

from trace_edge_path import Analog
from trace_paired_start import Endpoint
from trace_routes import tables
from trace_trigger import mapping


class Comparator(Endpoint):
    def __init__(self, directory, channel, rising, slope):
        sim = self.front = Analog(directory, band=20)
        self.sender, self.history = False, []
        self.rows, self.q, self.symbol = sim.rows, sim.q, sim.syms
        self.channel = channel
        sim.rising = rising
        q = self.q
        self.a, self.b = (26057, 38999) if rising else (38999, 26057)
        for ch in range(2):
            sim.input(ch, True, 32770 + ch)
        sim.levels(channel, rising, 1905, 2117)
        for ch in range(2):
            sim.input(ch, True, self.a + ch)
        for slot, mode, edge in ((2, 1, slope), (3, 0, 3)):
            for i, v in enumerate((0, 0, mode, edge, 0)):
                q.p(q.b + 0xc0 + 20*slot + 4*i, v, 4)
        q.call(2286, q.m + 0xef8, q.b + 0xc0, 1, q.status)
        q.call(3755, q.m + 0x800, q.status)
        q.call(3759, q.m + 0x800, q.status)
        self.setup = q.section()
        self.base = {1: 0x10000, 2: 0x20000, 3: 0}[slope]
        assert ('W', 0x20a50, self.base) in self.setup
        assert ('W', 0x20a58, 0x18000) in self.setup
        assert not any(0x20a10 <= a <= 0x20a34 for _, a, _ in self.setup)

    def exercise(self):
        q, sim = self.q, self.front
        before = q.g(q.cross + 8 + 2*40 + 16, 4)
        assert before == 0x18000
        assert self.apply(17, 37) == [('W', 0x20a50, self.base | 0x148)]
        assert self.apply(22, 68) == self.apply(17, 37) == []
        sim.route(0, 41)
        assert q.section() == [('W', 0x20e00, 0x11df)]
        for channel in (1 - self.channel, self.channel):
            sim.input(channel, True, self.b + channel)
            assert self.apply(17, 37) == []
            assert q.g(q.cross + 8 + 2*40 + 16, 4) == before
        assert self.apply(22) == []
        assert self.apply(17) == [('W', 0x20a50, self.base | 0x48)]
        assert not self.apply(17)
        for field, _ in self.rows[0][2][41, 0]:
            assert (field & 0x7ffffff) == 0xcd
            q.call(5029, sim.clock, field >> 27, int(field >> 27 == 7), q.status)
        q.call(5031, sim.clock, q.status, 0)
        assert q.section() == [('W', 0x20e00, 0x10df)]
        sim.restore()
        for i in range(2):
            sim.input(i, False, 32768)
        return dict(channel=self.channel, rising=sim.rising, start=self.base,
                    select=self.history[0][2], release=self.history[-1][2],
                    bandMHz=sim.band, analogGate=0x11df, neutralClock=0x10df, serialSteps=sim.count)


def verify(directory):
    names, edges, rows = tables(directory)
    route = {(a, b, n) for a, b, _, n in edges}
    assert {(41, 43, 0), (37, 68, 17), (68, 39, 22)} <= route
    assert [names[k] for k in ('AnalogFEMTrigger', 'TDCInput', 'TDCOutputEnabled',
                               'TopazDSFInput/StartTriggerSelect', 'StartTrigger')] == [41, 43, 37, 68, 39]
    start = mapping(directory)[0]
    assert start['name'] == 'start' and start['private'] == 2
    analog = [Comparator(directory, i, rising, slope).exercise()
              for slope in (1, 2, 3) for i in (0, 1) for rising in (False, True)]
    timing = []
    for divisor in (1250, 6250, 12500):
        for slope, base in ((1, 0x10000), (2, 0x20000), (3, 0)):
            endpoint = Endpoint(rows, divisor, False, slope=slope)
            assert endpoint.apply(17, 37) == [('W', 0x20a50, base|0x148)]
            assert endpoint.apply(22, 68) == []
            endpoint.arm(divisor)
            for state in (2,)*5 + (3, 5, 5, 5):
                endpoint.poll(state)
            assert endpoint.apply(22) == []
            assert endpoint.apply(17) == [('W', 0x20a50, base|0x48)]
            timing.append(dict(divisor=divisor, slope=slope, idle=base, start=base|0x148,
                               reference=0x18000, release=base|0x48, statesInjected=True))
    return dict(virtual=True, analog=analog, timing=timing, controller=start,
                pulses=0, pinWrites=0, physicalPropagationVerified=False)


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        sys.exit('usage: python3 -B tools/trace_compare_start.py NI_LINUX_DIRECTORY')
    print(json.dumps(verify(Path(sys.argv[1])), indent=2, sort_keys=True))
