"""Follow two-input Topaz rate settings to the virtual NI 26.8 bus.

Clock math, settings pointers, kernel timing writes and readout seeks come from NI.
Notification/storage infrastructure, clocks, the settings transfer between the
expert and kernel, board state, slot progress and the DMA target are fixtures.
This checks the same 8-tick geometry in both cases. It does not authorize
changing the active sampling mode or establish the layout of live ADC data.
"""
import argparse
from pathlib import Path
import json
from trace_rate_binding import Clock, fp, dmf_ids
from trace_interleave import modes
from trace_capture import Board, fetch
from trace_windows import allocation

RATIOS = (1, 500, 1250, 2500, 5000, 6250, 12500)
SPAN = 1 << 28
POINTS = 3840


class LinkedRate(Clock):
    # Keep the expert's getter/store instructions and replace notification calls only.
    def proxy(self, u, addr, *extra):
        if hasattr(self, "ports") and self.arg(0) in self.ports:
            assert self.arg(1) == self.obj and self.arg(2) == self.status
            assert addr - 0x600000 in (0x10, 0x18, 0x20, 0x28), hex(addr)
            return self.ret(self.ports[self.arg(0)])
        return super().proxy(u, addr, *extra)

    def head(self, *_):
        assert (self.arg(0), self.arg(1), self.arg(2)) == (self.obj, self.params, self.status)
        self.put(self.obj + 0xD8, self.params)
        self.put(self.obj + 0xD0, 1, 4)
        return self.ret()

    def connect(self):
        self.bind_flags()
        parent = self.allocate(0x9300)
        bank = self.allocate(0x1A900)
        self.parent, self.bank = parent, bank
        settings = self.allocate(0x640)
        self.ratebase = self.allocate(0x400)
        self.settings = settings
        slots = (
            0xE8,
            0xF0,
            0xF8,
            0x100,
            0x108,
            0x118,
            0x128,
            0x130,
            0x138,
            0x140,
            0x148,
            0x150,
            0x170,
            0x158,
            0x160,
            0x168,
            0x120,
            0x178,
            0x180,
            0x1A8,
            0x1B0,
            0x1B8,
            0x1C0,
            0x1C8,
            0x1D8,
            0x1E0,
        )
        nodes = (
            0x6D00,
            0x6BF8,
            0x1C48,
            0x7578,
            0x7680,
            0x7780,
            0x7880,
            0x7988,
            0x7C98,
            0x17150,
            0x172E8,
            0x17F08,
            0x380,
            0x196A8,
            0x19770,
            0x19838,
            0x7A88,
            0x19DB0,
            0x19EB0,
            0x2558,
            0x2250,
            0x167E8,
            0x16720,
            0x17FD0,
            0x158B8,
            0x1A7E0,
        )
        assert len(nodes) == len(set(nodes)) == len(set(slots)) == 26
        self.ports = {
            bank + n: self.dep[p] if p in self.dep else self.pin(p)
            for p, n in zip(slots, nodes, strict=True)
        }
        for node in self.ports:
            self.put(node, self.access)
        self.obj = parent + 0x8430
        self.hook(0x2461D0, self.head)
        # Parent, Topaz, interleaved and Lizard constructors bind all three
        # dependent objects. Stop before registering channel callbacks.
        self.piece(
            0x35687F,
            0x35DE88,
            rbx=parent,
            r12=self.params,
            r13=bank,
            r14=settings,
            r15=self.status,
            rbp=self.ratebase,
        )
        for slot, node in zip(slots, nodes):
            assert self.get(self.obj + slot) == self.ports[bank + node], hex(slot)
        self.divisor = self.get(self.obj + 0x188)
        self.outRate = self.get(self.obj + 0x190)
        assert self.divisor == settings + 0x1B0
        assert self.outRate == self.ratebase + 0x100
        assert self.get(self.obj + 0x198) == settings + 0x300
        # Reuse the two channel nodes of the controlled rate experiment.
        self.put(self.obj + 0x1E8, self.enable)
        self.put(self.obj + 0x1F0, self.enable + 8 * self.inputs)
        self.put(self.obj + 0x200, self.enable + 8 * self.inputs)


def acquire(div, mode, cores):
    # Fixed dual-input request with the existing simulated 8-tick packing.
    assert mode in (0, 4) and cores == ((0, 2) if mode == 0 else (0, 1, 2, 3))
    q = Board()
    q.initialize()
    q.slot_bytes = SPAN
    q.section()
    for off, value in ((0, div), (4, 0), (0x20, 1024), (0x24, 1024), (0x70, 8), (0x9C, 4)):
        q.p(q.tcfg + off, value, 4)
    q.p(q.tcfg + 0x18, 2)
    q.p(q.tcfg + 0x110, 4112)
    q.p(q.b + 0x3C0, 0, 4)
    q.p(q.b + 0xC0 + 3 * 20 + 8, 0, 4)
    q.p(q.b + 0x6C, mode, 4)
    q.p(q.cli + 0x68, sum(1 << c for c in cores), 4)
    fields = [q.g(q.tcfg + off, 4) for off in (0xD0, 0x118, 0x11C)]
    q.defaults()
    q.call(7650, q.m, q.status)
    setup = q.section()
    assert fields == [1, 0, 0]
    observed = [
        (key, value)
        for op, key, value in setup
        if op == "W" and key in (0x20420, 0x20424, 0x2042C, 0x20290, 0x20294, 0x20298, 0x2029C)
    ]
    assert observed == [
        (0x20424, 0),
        (0x20420, 0x30000000 | div),
        (0x2042C, 1),
        (0x20290, 128 * div),
        (0x20294, 0),
        (0x20298, 136 * div + 1),
        (0x2029C, 0),
        (0x20420, 0x8000000 | div),
    ]
    return q, tuple(setup)


def readouts(q):
    """Hold the original cursor and credit geometry constant across both modes."""
    size = POINTS * 8 + 256
    blocks = 7813
    assert allocation(q, POINTS)[1] == ("supplied", size)
    progress = (blocks + 1) * POINTS * 8
    assert progress < SPAN
    q.bus.update({0x2109C: progress, 0x210A0: 0, 0x210A4: 0, 0x210A8: 0, 0x201A0: 5})
    results = []
    indices = {0, 1, 2, blocks - 1, 1302, 2605}
    for bit in range(22, 28):
        n = (1 << bit) // (8 * POINTS)
        indices.update((n - 1, n, n + 1))
    for i in sorted(indices):
        start = i * POINTS
        ops = fetch(
            size,
            points=POINTS,
            records=2,
            index=0,
            slot_bytes=SPAN,
            window=(q, start, start + POINTS),
            acquiring=True,
        )["ops"]
        assert len(ops) == 29 and [
            (addr, val) for op, addr, val in ops if op == "W" and 0x21018 <= addr <= 0x21020
        ] == [(0x2101C, 0), (0x21020, SPAN), (0x21018, start * 8)]
        results.append(tuple(ops))
    return results


def check(root, *, include_750=False):
    dmf_ids(root)
    known = modes(root)
    clock = LinkedRate(root)
    clock.connect()
    output = []
    seeks = None
    for requested in (sorted((*RATIOS, 750)) if include_750 else RATIOS):
        control = None
        for average in (0, 1):
            ratio, table, w = clock.issue(requested, 3, average)
            factor = 2 if requested == 1 or average else 1
            mode = w[0x6E8]
            hz = fp(w[0xE8])
            assert ratio == requested * factor // 2 and mode == known[f"3/{factor}"][2] == w[0x710]
            assert ratio == clock.get(clock.settings + 0x1B0, 4)
            assert hz == 2.5e9 / requested == fp(clock.get(clock.outRate))
            for channel in (0, 1):
                assert (channel, factor, mode, w[0x400 + channel], channel * 2) in table
            cores = w[0x400] + w[0x401]
            q, setup = acquire(ratio, mode, cores)
            windows = readouts(q)
            if seeks is None:
                seeks = windows
            assert windows == seeks
            if control is None:
                control = setup
            else:
                assert len(control) == len(setup)
                changes = [(a, b) for a, b in zip(control, setup, strict=True) if a != b]
                if requested == 1:
                    assert not changes
                else:
                    expected = [(0x20E5C, 0x811180, 0x811184)] * 3 + [
                        (0x20E5C, 0x810180, 0x810184),
                        (0x20420, 0x30000000 | (requested // 2), 0x30000000 | requested),
                        (0x20290, 64 * requested, 128 * requested),
                        (0x20298, 68 * requested + 1, 136 * requested + 1),
                        (0x20420, 0x8000000 | (requested // 2), 0x8000000 | requested),
                    ]
                    assert changes == [(("W", a, x), ("W", a, y)) for a, x, y in expected]
            output.append(
                dict(
                    requestedDivisor=requested,
                    averagingAttribute=average,
                    nominalSamplesPerSecond=hz,
                    mode=mode,
                    cores=list(cores),
                    hardwareDivisor=ratio,
                    before=128 * ratio,
                    after=136 * ratio + 1,
                    setupOperations=len(setup),
                    readoutChecks=len(windows),
                )
            )
    return dict(
        expert="NI-SCOPE 26.8",
        fixedGeometry=dict(before=1024, after=1024, timingFactor=8, windowGroups=POINTS),
        actualHardware=False,
        realLaneOrderVerified=False,
        links=26,
        rows=output,
    )


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("run without -O")
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("package", type=Path)
    p.add_argument("--include-750", action="store_true", help="include the 600 ns single-card profile")
    args = p.parse_args()
    print(json.dumps(check(args.package, include_750=args.include_750), sort_keys=True, indent=2, allow_nan=False))
