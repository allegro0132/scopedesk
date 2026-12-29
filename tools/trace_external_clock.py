"""Clock input checks against NI 26.8 on a virtual, electrically idle bus.

Read only the pinned local packages. k3599 sees the actual PLL settings
created during k3585 and a modeled, already committed backplane clock.
MRU selector writes are tested independently in trace_front_io.py.
There is no real clock, card access or PLL lock observation in this test.
"""
from contextlib import redirect_stdout
from io import StringIO
import json
from pathlib import Path
import sys

from trace_dma import k
from trace_phase_clock import unchanged_path

STATUS = 0x20e14
COUNTER = 0x20e24
SERIAL = 0x20e54
READY = 0x20e58
DATA = 0x20e5c


def reset():
    return [('W', STATUS, 1), ('R', STATUS, 13), ('R', STATUS, 13),
            ('W', STATUS, 2), ('R', STATUS, 0), ('R', STATUS, 0)]


def serial(word):
    return [('R', READY, 1), ('W', DATA, word), ('W', SERIAL, 0x20a1710), ('R', READY, 1)]


def acknowledge(status=0):
    return [('R', STATUS, status), ('W', STATUS, 4)]


def count(word):
    return [('W', COUNTER, 1), ('R', COUNTER, word), ('R', COUNTER, word)]


class Clock:
    def __init__(self):
        b, clock, cfg, shadow = unchanged_path(0)
        self.b, self.clock, self.cfg = b, clock, cfg
        # Use the real clock handler and copy the PLL's boot settings
        # rather than reusing the constructor's 100 MHz placeholder.
        assert b.syms[k(3599)] not in b.handlers
        params = (10_000_000, 10_000_000, 2_500_000_000, 0, 1 << 32, 2)
        assert tuple(b.g(clock+0x108+8*i) for i in range(6)) == params
        b.copyfill(cfg+0x48, clock+0x108, 0x34)
        b.p(cfg+0x20, 2_500_000_000*10**6)
        b.p(cfg+0x80, 65535, 4)
        b.p(cfg+0x84, 21223, 4)
        b.p(cfg+0x88, 57600, 4)
        b.p(shadow, 21223, 2)
        b.copyfill(clock+0x18, cfg, 0xc4)
        self.changes = b.alloc(4)

    def select(self, sample=False, hz=2_500_000_000, delta=0, fault=0, expected=None, recovery=False):
        b, clock, cfg = self.b, self.clock, self.cfg
        # Fractional Hz are expressed in microhertz. The count is per
        # 16 kHz at the Sample Clock input, including any external source.
        word = hz//16000 + delta
        b.p(cfg, 2 if sample else 0, 4)
        b.p(cfg+0x20, hz*10**6)
        b.ops.clear()
        b.bus.update({COUNTER: word, 0x20e00: 0x10dd if sample else (0x10df if recovery else 0x20df), STATUS: 0})
        b.p(self.changes, 1, 4)
        b.ack_readback = fault
        try:
            with redirect_stdout(StringIO()):
                b.call(3599, clock, cfg, 0, self.changes, b.status)
        except RuntimeError as exc:
            assert expected and str(exc).startswith("NI status " + expected), str(exc)
        else:
            assert not expected and b.g(clock+0x170, 4) == 1 and b.g(self.changes, 4) == 1
        edges = [(op, a, v) for op, a, v in b.ops if op in ('W', 'R')]
        if sample:
            check = reset()+serial(0x5b007a)+count(word)
        elif recovery:
            check = reset()+acknowledge()+serial(0x5b0012)+serial(0x100004)+serial(0xf29)+acknowledge()*3
        else:
            check = reset()+acknowledge()+acknowledge(fault)
        assert edges == check, edges
        return word

    def drift(self, difference):
        b = self.b
        b.bus.update({0x20e2c: 156250+difference, 0x20e30: 156250})
        b.ops.clear()
        result = b.call(3593, self.clock, b.status)
        assert b.ops == [('R', 0x20e30, 156250), ('R', 0x20e2c, 156250+difference)]
        assert result == int(difference<=1562)
        return result


def run():
    clocks = [1_250_000_000, 1_400_000_000, 1_875_000_000, 2_000_000_000, 2_499_999_999, 2_500_000_000]
    model = Clock()
    model.select()
    observed = {}
    for hz in clocks:
        observed[hz] = model.select(True, hz)
        model.select(recovery=True)
    for delta in (-1562, 1562):
        model.select(True, delta=delta)
        model.select(recovery=True)
    for delta in (-1563, 1563, -156250):
        Clock().select(True, delta=delta, expected='fffcf187')
    Clock().select(fault=8, expected='fffcf1cb')
    drift = {n: model.drift(n) for n in (-1, 0, 1562, 1563)}
    return dict(hardwareAccess=False, fixture="NI 26.8 k3599, k3586, k3593",
                referenceHz=10_000_000, lockLossFlag=8, referenceAck=4,
                measuredCounts=observed, countUnitHz=16000, sampleToleranceCounts=1562,
                sampleCountError="0xfffcf187", pllLockError="0xfffcf1cb",
                samplePLLWord="0x5b007a", restorePLLWords=["0x5b0012", "0x100004", "0xf29"],
                comparison2Cminus30=drift)


if __name__ == "__main__":
    if not __debug__ or len(sys.argv)!=2 or not Path(sys.argv[1]).is_dir():
        raise SystemExit("usage: python3 -B tools/trace_external_clock.py NI_LINUX_DIRECTORY")
    print(json.dumps(run(), indent=2))
