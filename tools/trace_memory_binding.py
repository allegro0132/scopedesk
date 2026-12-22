"""Reconstruct NI 26.8 memory geometry for a pair of enabled inputs.

The fixtures supply the memory quantity, acquisition type and idle device.
No live host, board, hardware address or DMA mapping is used.
"""
import argparse
import json
from pathlib import Path
import struct
import sys

from trace_count_binding import Mapped
from trace_fetch import Settings
from trace_frontend import TOPAZ
from trace_windows import Board


def attributes(root):
    """DMF registration IDs, including 64-bit dependency nodes for points."""
    import re
    from trace_calibration import Machine, READ_EXEC
    from trace_probe_route import DMF
    header = (root / "files/usr/include/niScope.h").read_text(encoding="latin1")
    binary = (root / "files/usr/lib/x86_64-linux-gnu/libniscopedmf2u.so.26.8.0").read_bytes()
    m = Machine(binary, DMF)
    for page in (0xDC000, 0xDE000):
        m.u.mem_map(page, 4096, READ_EXEC)
        m.u.mem_write(page, binary[page:page+4096])
    for label, public, internal, start, typ in (
        ("HORZ_NUM_RECORDS", 0x118C31, 0x1309, 0xDCBD7, 1),
        ("ONBOARD_MEMORY_SIZE", 0x118C75, 0x1471, 0xDCCA8, 1),
        ("HORZ_MIN_NUM_PTS", 0x1312D9, 0x1A80, 0xDEC6B, 3),
    ):
        assert len(re.findall(r"^#define\s+NISCOPE_ATTR_" + label + r"\s+.*?\(" +
                              hex(public) + r"\),\s*ViInt32", header, re.M)) == 1
        m.run(start, {0xDCBD7: 0xDCBEF, 0xDCCA8: 0xDCCC3, 0xDEC6B: 0xDEC86}[start])
        assert [m.arg(i) for i in range(1, 5)] == [public, internal, 1, typ]


class Memory(Settings):
    """Keep the number of resident slots distinct from requested triggers."""
    offsets = (
        0x2958, 0x2758, 0x2858, 0x2A58, 0xA3A0, 0x1730, 0x1A40, 0x1938, 0x16178,
        0x167E8, 0x172E8, 0x173B8, 0x176E0, 0x177A8, 0x17618, 0xE278, 0x155B0,
        0x19F90, 0xDB70,
    )

    def ext(self, u, addr, *args):
        if self.proxies[addr] == "memmove":
            return self.copy(u, addr)
        if self.proxies[addr] == "_Z10_memDeletePv":
            return self.ret()
        if self.proxies[addr] == "_Z15_memNewUsingCRTm19tMemAllocationFlagsPi":
            return self.ret(self.allocate(self.arg(0)))
        return super().ext(u, addr, *args)

    def proxy(self, u, addr, *args):
        key = self.arg(0)
        if key in getattr(self, "labels", {}):
            off = addr - 0x600000
            if off in (0x20, 0x28) and self.arg(1) == self.memory and self.arg(2) == self.status:
                return self.ret(key)
            if off == 0x38:
                assert self.labels[key] == 0x1A40
                return self.ret(0)
            if off in (0x20, 0x28) and self.arg(1) == self.status:
                self.seen.append(self.labels[key])
        return super().proxy(u, addr, *args)

    def constants(self):
        # Common Topaz parameter setup, followed by channel count,
        # one memory path, and selection of the first allocator.
        self.graph = g = self.allocate(0x1B800)
        self.params = g + 0x1A7F0
        model = self.allocate(128)
        self.put(model+0x18, TOPAZ, 4)
        self.put(model+0x20, 2, 4)
        self.piece(0x33FABE, 0x33FAC3, rdi=g, rsi=model, rdx=self.status)
        self.piece(0x340557, 0x34056E, r15=g, r12=model)
        self.piece(0x341061, 0x341308, r15=g, r12=model)
        self.piece(0x340C3D, 0x340C44)
        self.piece(0x3411C4, 0x3411CB, r15=g)
        self.params_used = [self.get(self.params + k, 4) for k in
                            (0x250, 0x258, 0x260, 0x300, 0x7F0, 0xA10)]
        assert self.params_used == [448, 128, 512, 2, 1, 0], self.params_used
        for k in (0x250, 0x258, 0x260, 0x300, 0x7F0, 0xA10):
            assert self.get(self.params+k+4, 4) == (2 if k==0x7F0 else 1), hex(k)

    def bindings(self):
        g = self.graph
        for start, end, primitive, accessor, key, argument in (
            (0x1BC6AD, 0x1BC6B9, 0x1640, 0x1730, 0x1309, "r14"),
            (0x1BC4ED, 0x1BC4FB, 0x2668, 0x2758, 0x1960, "rbx"),
            (0x1BC513, 0x1BC51F, 0x2768, 0x2858, 0x1961, "rbx"),
            (0x1BC530, 0x1BC544, 0x2868, 0x2958, 0x1471, "rbx"),
            (0x1BC25B, 0x1BC26D, 0x1840, 0x1938, 0x1A80, "rbx"),
        ):
            self.piece(start, end, **{argument: g})
            assert (self.arg(0), self.arg(1)) == (key, g+primitive)
            if key == 0x1A80:
                self.piece(0x19C81E, 0x19C856, rbx=g+primitive)
                assert self.get(g+accessor) == 0x45E700
            else:
                self.piece(0x19BB7A, 0x19BBB2, rbx=g+primitive)
                assert self.get(g+accessor) == 0x45E2A0

    def initialize(self):
        self.constants()
        self.bindings()
        self.memory = c = self.client(0x48FFD8, 0x26A810)
        self.hook(0x37F2E0, self.allocated)
        self.ports = {k: self.node(self.device+k) for k in self.offsets}
        self.labels = {v: k for k, v in self.ports.items()}
        self.hook(0x1B3090, Mapped.no_label.__get__(self))
        self.ref = ref = self.allocate(0x7DA0)
        self.piece(0x2D5B90, 0x2D5BCF, rdi=ref, rsi=self.k)
        self.call(0x269230, c, self.obj, self.device, ref, 0, self.status)
        assert self.get(self.get(c+0x1C8)) == 0x49B748
        for j, field in ((0x1B0, 0xB0), (0x1B8, 0xB4), (0x1C0, 0xBC)):
            writer = self.get(c+j)
            link = self.get(writer+16)
            assert self.get(link+8) == self.k+field
            assert link == ref+0x1770+((field-0xB0)//4)*0xC8

    def calculate(self, total, pre, post, requested=2):
        c = self.memory
        assert 0 <= pre and 0 <= post and 1 <= pre+post <= 1<<28
        assert total in (1<<29, 1<<30, 1<<31)
        self.seen = []
        self.saved = {}
        for p in self.channel_nodes:
            self.values[p] = 1
        for k, v in {
            0xDB70: 1, 0x2958: total, 0x16178: 2, 0x1938: pre+post, 0x1A40: pre+post,
            0x177A8: post, 0x176E0: pre, 0x2A58: 0x278B, 0x19F90: 0, 0x1730: requested,
        }.items():
            self.values[self.ports[k]] = v
        self.call(0x26A810, c, self.status)
        got = [self.get(self.k+o, 4) for o in (0xB0, 0xB4, 0xBC)]
        size = slot_bytes(pre+post)
        assert got == [total//size, size//2, total], (got, total, pre+post)
        assert self.saved[self.ports[0x2758]] == total//size
        assert self.saved[self.ports[0x2858]] == size//4
        assert [self.get(self.get(c+0x188) + j*8) for j in range(2)] == self.channel_nodes
        assert self.seen == [
            0xE278, 0x173B8, 0xDB70, 0x19F90, 0x167E8, 0x16178, 0x2958,
            0x177A8, 0x176E0, 0x1938, 0x2A58, 0x155B0, 0x16178, 0x2958,
        ]
        return got


class Resident(Board):
    """Apply the three fields produced by libnihsdeu to the kernel fixture."""
    def call(self, number, *args):
        if number == 7651 and hasattr(self, "resident"):
            assert self.cli == self.b+0x10 and self.g(self.b+0xB8, 4) == 2
            for offset, value in zip((0xB0, 0xB4, 0xBC), self.resident, strict=True):
                self.p(self.b+offset, value, 4)
        return super().call(number, *args)


def window(fields, sizes, counts, resident, n, analog):
    assert 1 <= n <= resident[0]
    q = Resident()
    q.initialize()
    q.section()
    q.resident = resident
    post, pre = struct.unpack("<II", counts)
    q.p(q.tcfg, 1, 4)
    q.p(q.tcfg+4, int(analog), 4)
    q.p(q.tcfg+0x20, int.from_bytes(counts, "little"))
    q.p(q.tcfg+0x18, n)
    q.p(q.tcfg+0x110, 4112)
    q.p(q.b+0x3C0, 0, 4)
    q.p(q.b+0xC0+3*20+8, int(analog), 4)
    if analog:
        q.p(q.tcfg+8, 171, 4)
        q.p(q.tcfg+12, 73, 4)
        q.p(q.b+0xC0+3*20+12, 1, 4)
    for key, value in fields.items():
        q.p(q.b+key, value, 4)
    for key, value in zip((0x240, 0x244, 0x24C), sizes, strict=True):
        q.p(q.b+key, value, 4)
    q.p(q.cli+0x68, 15, 4)
    q.defaults()
    q.call(7650, q.m, q.status)
    ops = q.section()
    slots, words, capacity = resident
    used = slots*words*2
    assert used <= capacity <= 1 << 31
    expected = {
        0x20290: (pre+15)//16, 0x20294: 0, 0x20298: (post+79)//16+1,
        0x2029C: 0, 0x202A0: n, 0x202A4: 0, 0x21014: 2*words, 0x21010: used,
    }
    actual = [(k, v) for op, k, v in ops if op == "W" and k in expected]
    assert len(actual) == len(expected) and dict(actual) == expected, actual
    return q, len(ops)


def slot_bytes(points):
    # Dual input, two bytes per sample. Extra words are added before the
    # byte conversion. The minimum slot is in bytes.
    return ((max(512, (points*2 + 448)*2)+127)//128)*128


def stamps(n, analog, ticks):
    """NI k8844 must separate each tag by occurrence even at the last slot."""
    raw, rows = [], []
    t = 13_000_000
    for i in range(n):
        dt = 690001 + 57*i
        ref = t + dt
        fine = ((ref+3) << 12) | (i%16 << 8) | (72+i%97)
        stop = dt+ticks+1
        rows.append([0, ref, fine if analog else 0, t, ref, stop*8])
        for tag, val in ((2,t), (3,ref), (7,ref), (5,fine), (4,stop)):
            if analog or tag != 5:
                raw.append((tag << 61) | val)
        t = ref+ticks+50+i
    if analog:
        for i in range(5, len(raw), 5):
            raw[i-1], raw[i] = raw[i], raw[i-1]
    assert len(raw) == (4+int(analog))*n
    return raw, rows


def inspect_slots(q, n, analog, resident, ticks):
    from trace_capture import decode_record, fetch
    words, events = stamps(n, analog, ticks)
    span = 2*resident[1]
    assert span > 2*30976 and not span%128
    checks = 0
    reads = 0
    for slot in sorted({0, n//2, n-1}):
        r = decode_record(words, stride=4, tdc=analog, index=slot, capacity=n)
        assert r["ready"] and r["slots"] == events[slot]
        checks += 1
        # Check the physical slot and modulo arithmetic. The reported end
        # here is provided by a synthetic timing service, not the stamps.
        for length, size in ((16640, 4096), (30976, 7680)):
            for pos in (0, span-length, span, 3*span+128):
                result = fetch(length, points=size, records=n, index=slot, slot_bytes=span,
                               window=(q, pos//4, pos//4+size), columns=2, resident=resident)
                ops = result["ops"]
                assert len(ops) == 29
                assert [(a,v) for op,a,v in ops if op == "W" and a in (0x2101C,0x21020,0x21018)] == [
                    (0x2101C, slot*span), (0x21020, (slot+1)*span), (0x21018, slot*span + pos%span)
                ]
                reads += 1
    return checks, reads


def check(root):
    import gc
    from trace_segmented import layout
    from trace_capture import decode_record
    attributes(root)
    mem = Memory(root)
    mem.initialize()
    a = Mapped(root)
    a.connect()
    a.bind_sizes()
    a.bind_mode()
    _, sizes = Settings(root).compute(3, 1, True)
    assert sizes == (4, 2, 2)
    options = []
    tests = comparisons = reads = events = ops = 0
    # Include every rounding residue, both ends of the word pair and the
    # minimum ABI sizes. These are arithmetic inputs, not supported settings.
    for cap in (1<<29, 1<<30, 1<<31):
        for points in (*range(1, 130), 1024, 4097, 5279872, 5279936, 8388384):
            mem.calculate(cap, points//2, points-points//2)
            comparisons += 1
    for origin in range(4):
        mode = layout(origin)
        before = 2*mode.pre
        length = 2*(mode.pre+mode.post)+64
        result, fields = a.program(1, 0, before, length)
        assert result[1:] == (1, 4, (0, 1, 2, 3))
        post, pre = struct.unpack("<II", result[0])
        assert (pre, post) == (before, length-before)
        for power in (29, 30, 31):
            capacity = 1 << power
            resident = mem.calculate(capacity, pre, post)
            packed, size = resident[0], 2*resident[1]
            want = [1, 2, 4, 8, 16, packed]
            if origin == 0:
                options.append(dict(capacityBytes=capacity, residentSlots=packed, slotBytes=size,
                                    reservedBytes=packed*size, unusedBytes=capacity-packed*size,
                                    requestedTriggers=want))
            for n in want:
                assert mem.calculate(capacity, pre, post, n) == resident
                for analog in (False, True):
                    q, steps = window(fields, sizes, result[0], resident, n, analog)
                    tests += 1
                    ops += steps
                    if origin == 0 and n in (16, packed):
                        e, r = inspect_slots(q, n, analog, resident, mode.post//8+9)
                        events += e
                        reads += r
                    del q
                    gc.collect()
        print("origin", origin, "traces", tests, "fetches", reads, file=sys.stderr, flush=True)
    # A decoded frame can hold large counts. Check all 16 ordinals, not
    # just the first and last. No value is used to start a real capture.
    for analog in (False, True):
        words, rows = stamps(16, analog, 170001)
        for i, row in enumerate(rows):
            decoded = decode_record(words, stride=4, tdc=analog, index=i, capacity=16)
            assert decoded["ready"] and decoded["slots"] == row
            events += 1
    return dict(ni="26.8", fixture=True, physicalValidation=False,
                assumptions=dict(dualInput=True, interleaved=True, bytesPerWord=2, normalAcquisition=True,
                                 pointsPerInput=length, requestedGroups=length//2-32),
                extraWords=mem.params_used[0], alignmentBytes=mem.params_used[1],
                minimumBytes=mem.params_used[2], allocator=mem.params_used[-1], plans=options,
                formatChecks=comparisons, controllerTraces=tests, controllerOperations=ops,
                eventDecodes=events, seekChecks=reads, seekOperations=29*reads)


if __name__ == "__main__":
    if not __debug__:
        sys.exit("NI traces require assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    args = parser.parse_args()
    print(json.dumps(check(args.root), sort_keys=True, indent=2))
