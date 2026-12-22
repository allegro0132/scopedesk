"""Virtual Tomic comparator -> StartTrigger -> PXI_Trig0 -> B start.

Only the Linux driver's channel, level, clock and route commands are
observed. The two machines have no physical connection and the harness
supplies their controller states. No claim about propagation or phase.
"""
import json
from pathlib import Path
import sys

from trace_compare_start import Comparator
from trace_paired_start import Endpoint
from trace_routes import tables


def endpoint(directory, channel, rising, output_last):
    a = Comparator(directory, channel, rising, 1)
    a.sender = True
    sim, q = a.front, a.q
    before = q.g(q.cross + 8 + 2*40 + 16, 4)
    assert before == 0x18000
    assert a.apply(17, 37) == [('W', 0x20a50, 0x10148)]
    assert a.apply(22, 68) == []
    sim.route(0, 41)
    assert q.section() == [('W', 0x20e00, 0x11df)]
    changes = [('W', 0x20a10, 0x120), ('W', 0x20a50, 0x450148)]
    assert a.apply(9, 39, output_last=output_last) == (changes[::-1] if output_last else changes)
    for i in [1-channel, channel]:
        sim.input(i, True, a.b+i)
        assert a.apply(17, 37) == a.apply(9, 39) == []
        assert q.g(q.cross + 8 + 2*40 + 16, 4) == before
    assert a.apply(9) == [('W', 0x20a10, 0x20)] and not a.apply(9)
    assert not a.apply(22)
    assert a.apply(17) == [('W', 0x20a50, 0x450048)] and not a.apply(17)
    for field, _ in a.rows[0][2][41, 0]:
        assert field & 0x7ffffff == 0xcd
        q.call(5029, sim.clock, field >> 27, int(field >> 27 == 7), q.status)
    q.call(5031, sim.clock, q.status, 0)
    assert q.section() == [('W', 0x20e00, 0x10df)]
    sim.restore()
    for i in range(2):
        sim.input(i, False, 32768)
    return dict(channel=channel, rising=rising, outputLast=output_last,
                serialSteps=sim.count, route=[[hex(x), hex(v)] for _, x, v in a.history])


def verify(directory):
    names, edges, rows = tables(directory)
    assert [names[k] for k in ('AnalogFEMTrigger', 'TDCInput', 'TDCOutputEnabled',
                               'TopazDSFInput/StartTriggerSelect', 'StartTrigger', 'PXI_Trig0')] == [41, 43, 37, 68, 39, 2]
    assert {(41, 43, 0), (37, 68, 17), (68, 39, 22), (39, 2, 9), (2, 68, 17)} <= {
        (x, y, row) for x, y, _, row in edges}
    examples = [endpoint(directory, ch, up, last) for ch in (0, 1)
                for up in (False, True) for last in (False, True)]
    timing = []
    for divisor in (1250, 6250, 12500):
        for active in (False, True):
            a, b = [Endpoint(rows, divisor, False) for _ in range(2)]
            a.sender = True
            assert a.apply(17, 37) == [('W', 0x20a50, 0x10148)]
            assert not a.apply(22, 68)
            b.select()
            assert a.apply(9, 39, output_last=True) == [('W', 0x20a50, 0x450148), ('W', 0x20a10, 0x120)]
            for card in (b, a):
                card.arm(divisor)
                for _ in range(6):
                    card.poll(2)
                for _ in range(3):
                    card.poll(5 if active else 2)
            assert a.apply(9) == [('W', 0x20a10, 0x20)]
            assert not a.apply(22)
            assert a.apply(17) == [('W', 0x20a50, 0x450048)]
            listener = b.close()
            timing.append(dict(divisor=divisor, lastState=5 if active else 2, listener=listener))
    return dict(virtual=True, statesInjected=True, physicalPropagationVerified=False,
                samplingPhaseVerified=False, frontPanelWrites=0, softwarePulses=0, source=examples, timing=timing)


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        sys.exit("usage: trace_joint_gate.py NI_LINUX_DIRECTORY")
    print(json.dumps(verify(Path(sys.argv[1])), sort_keys=True, indent=2))
