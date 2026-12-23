"""Connect NI-SCOPE's clock builder to the 5160 PLL and TClk virtual bus.

This is a hermetic interoperability test of selected methods. All PCI reads,
the unchanged-frequency precondition, timers and status replies are modelled.
The divider tests do not emulate a chassis, cable, loop response or clock lock.
No .deb script, kernel module or hardware is loaded.
"""
import json
from pathlib import Path
import sys

from trace_capture import Board
from trace_phase_binding import Settings, phase, setup, single
from trace_dma import k

# Two scalar pairs archived with docs/phase-ni.json. The runtime driver
# must always derive these from the current, validated card calibration.
PROFILES = {"A": (0x5651ff09, 21223), "B": (0x56534c0c, 21152)}
PERIOD_AS = 400_000_000
SERIAL = 0x06061701


def model_code(current, zero, step, delay):
    """The unsigned 32-bit subtraction in the Linux object is intentional."""
    if current == 0:
        return zero
    if delay == 0:
        return current
    phase_as = ((current - zero) & 0xffffffff) * step + delay
    return zero + ((phase_as % PERIOD_AS) + step // 2) // step


class ClockBoard(Board):
    # Clock status is an input to the emulation. Preserve the normal
    # simulated reset sequence until the clock has been configured.
    ack_readback = None

    def onwrite(self, off, val):
        super().onwrite(off, val)
        if off == 0x20e14 and val == 4 and self.ack_readback is not None:
            self.bus[off] = self.ack_readback


def unchanged_path(ack_readback=1):
    b = ClockBoard()
    b.initialize()
    b.ack_readback = ack_readback
    clock = b.m + 0x580
    shadow = b.chuck + 0x1f0
    assert b.g(clock + 16) == PERIOD_AS and b.g(clock + 0xf0) == b.chuck
    assert b.g(shadow, 2) == 0 and b.g(b.g(clock) + 0x38) == b.syms[k(3594)]
    v = b.alloc(0xc4)
    b.copyfill(v, clock + 0x18, 0xc4)
    # Preserve all PLL parameters. Simulate the committed reference case.
    # No claim about the initial phase of a real, previously powered card.
    b.p(v, 0, 4)
    b.p(clock + 24, 0, 4)
    b.p(clock + 0x170, 1, 4)
    b.bus.update({0x20e00: 0x10df, 0x20e04: 0x10211, 0x20e0c: 0x20, 0x20e14: 0})
    b.ops.clear()
    return b, clock, v, shadow


def exercise(expert, raw, zero, requests=None, ack_readback=1):
    b, clock, cfg, shadow = unchanged_path(ack_readback)
    assert b.g(b.g(clock + 0x178) + 0x24, 4) == 572000
    step = int(1e18 / single(raw) + 0.5)
    segment = []
    current = 0
    if requests is None:
        requests = (0, 0, step // 2 - 1, step // 2 + 1, 75_000_000, -100_000_000,
                    25_000_000, 400_000_000, 900_000_000, -900_000_000)
    for request in requests:
        setup(expert, raw, zero)
        assert phase(expert, 0., request * 1e-18) == (zero, step)
        # Translate the explicitly tested logical fields into a Tomic
        # clock settings fixture. The register values still come from NI.
        for offset, value in ((0x80, 65535), (0x84, zero), (0x88, step), (0x8c, 0)):
            b.p(cfg + offset, value, 4)
        b.p(cfg + 0x90, request)
        prior = b.bus[0x20e14]
        b.call(3588, clock, cfg, 0, b.status)
        code = model_code(current, zero, step, request)
        prefix = [('R', 0x20e14, prior), ('W', 0x20e14, 4)]
        locks = [('R', 0x20e14, ack_readback), ('W', 0x20e14, 4)]
        ops = b.section()
        frame = [('R', 0x20e58, 1), ('W', 0x20e5c, code),
                 ('W', 0x20e54, SERIAL), ('R', 0x20e58, 1), ('T', 572000, 2)]
        assert ops == prefix + (frame + locks if current != code else []) + locks, ops
        assert b.g(shadow, 2) == code and b.g(cfg + 0x90) == 0
        segment.append([request, code, len(ops)])
        current = code
    return dict(zero=zero, stepAS=step, requestsAS_codes_operations=segment)


def clock_stages(expert):
    """Exercise the actual 4-stage request shapes with status forced to 0.

    NI acknowledges even an unchanged shadow. The Mac controller only
    rechecks the idle state when there is no change. No command to the
    phase DAC occurs in either case for an unchanged code.
    """
    moves = (-200000, -150000, -100000, -1, 0, 1, 53000, 147000, 200000)
    result = {}
    for card, profile in PROFILES.items():
        trials = []
        for fs in (moves if card == "B" else (0,)):
            requests = (0, 100_000_000 if card == "B" else 0, fs*1000, 0)
            data = exercise(expert, *profile, requests=requests, ack_readback=0)
            _, codes, counts = zip(*data["requestsAS_codes_operations"])
            assert codes[-1] == codes[-2] and counts[0] == 11 and counts[-1] == 4
            assert counts[1] == (11 if card == 'B' else 4)
            trials.append(dict(correctionFS=fs, codes=codes, operations=counts))
        result[card] = trials
    return dict(modeledStatus=0, trialFS=dict(A=0, B=100000), byCard=result)


def divider():
    b = Board()
    b.initialize()
    t = b.alloc(0x80)
    b.call(805, t, b.dsf, b.m + 0xfc8, b.cross, b.timing, b.status)
    b.bus[0x20914] = 0
    b.bus[0x20910] = 0x80000000
    assert b.g(b.g(t) + 0x10) == b.syms[k(10850)] and b.g(b.g(t) + 0x60) == b.syms[k(10851)]
    b.ops.clear()
    phases = []
    for n, words in ((8, (0, 0, 0x207)), (16, (2, 0, 0x407)), (40, (8, 8, 0x607)),
                     (125, (30, 25, 0x704)), (160, (38, 30, 0x407))):
        b.call(10850, t, n, b.status)
        assert b.g(t + 0xc, 4) == n
        ops = b.section()
        payload = [(addr, value) for op, addr, value in ops if op == 'W']
        expected = [(0x20910, 1)] + [(0x20900 + i * 4, v) for i, v in enumerate(words)
                                       if n != 16 or i != 1] + [(0x20910, 0x100)]
        assert payload == expected, payload
        assert all(op == 'W' or (op, addr, value) == ('R', 0x20914, 0) for op, addr, value in ops)
        phases.append([n, *words])
    for ticks in (0, 1, 4, 8):
        b.call(10851, t, ticks, b.status)
        ops = b.section()
        assert [(a, v) for op, a, v in ops if op == 'W'] == [(0x20910, 64), (0x20910, 0)] * ticks
    return phases


def main(folder):
    expert = Settings((folder / 'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes())
    return dict(device='PXIe-5160', version='26.8', emulated=True, periodAS=PERIOD_AS, serial=hex(SERIAL),
                settleTimer=572000, timerUnit=2, divider=divider(),
                cards={name: exercise(expert, *profile) for name, profile in PROFILES.items()},
                zeroStatus=clock_stages(expert), hardwareWrites=0, phaseMeasured=False, synchronized=False)


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit("usage: python -B tools/trace_phase_clock.py NI_LINUX_DIRECTORY")
    print(json.dumps(main(Path(sys.argv[1])), indent=2, sort_keys=True))
