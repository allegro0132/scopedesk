"""Cross-check Topaz input tables in the pinned NI-SCOPE 26.8 package.

Uses only local files, virtual x86 memory and the simulated bus of
trace_capture.py. No physical device access or calibration data.
"""
import hashlib
import json
from pathlib import Path
import struct
import sys

from unicorn import Uc, UC_ARCH_X86, UC_MODE_64, UC_PROT_READ, UC_PROT_EXEC, UC_PROT_WRITE
from trace_dma import args, rip, rsp, rax, regid
from trace_capture import Board

EXPERT = "7b3aedbd3e28db8169d431a758f44171cab8c9de88fbec9830f50d7904e6fa00"
TOPAZ = 0x76D0C4C4
CONTROL = 0x7658C4C4
VECTORS = [
    (0x1a8b0, "ohms", "d"), (0x1a8d8, "impedanceIDs", "I"),
    (0x1a900, "rangesVpp", "d"), (0x1a928, "rangeIDs", "I"),
    (0x1aaa0, "offsetHighZ", "d"), (0x1aac8, "offset50", "d"),
    (0x1a950, "bandwidthHz", "d"), (0x1a9a0, "bandwidthIDs", "I"),
    (0x1ac68, "auxiliary", "d"), (0x1aa58, "coupling", "I"),
]


def attributes(data, product, bad=False, *, scalars=None):
    if hashlib.sha256(data).hexdigest() != EXPERT:
        raise ValueError("NI-SCOPE 26.8 expert mismatch")
    assert b"tTomicAttributes" in data[0x3c1ca0:0x3c1cc0]
    entry, = struct.unpack_from("<Q", data, 0x4a15c0 + 12 * 8)
    assert entry == 0x342c10
    u = Uc(UC_ARCH_X86, UC_MODE_64)
    for page in (0x1b4000, 0x1b5000, 0x24c000, 0x33f000, 0x340000, 0x341000, 0x342000):
        u.mem_map(page, 4096, UC_PROT_READ | UC_PROT_EXEC)
        u.mem_write(page, data[page:page + 4096])
    u.mem_map(0x390000, 0x40000, UC_PROT_READ)
    u.mem_write(0x390000, data[0x390000:0x3d0000])
    obj, device, status, stack = 0x500000, 0x520000, 0x521000, 0x54f008
    u.mem_map(obj, 0x50000, UC_PROT_READ | UC_PROT_WRITE)
    u.mem_write(device + 0x18, struct.pack("<I", product))
    u.mem_write(status + 8, struct.pack("<i", -1 if bad else 0))
    u.reg_write(rsp, stack)
    for r, x in zip(args, (obj, device, status)):
        u.reg_write(r, x)
    # Stop before the common attribute initializer. Model only its
    # preallocated empty vectors. All scalar values are supplied by NI.
    stop = 0x342c20 if bad else 0x33fabe
    u.emu_start(entry, stop, count=200, timeout=100000)
    assert u.reg_read(rip) == stop
    if bad:
        assert not any(u.mem_read(obj, 0x1ad00))
        return {}
    for i, (off, _, _) in enumerate(VECTORS):
        p = 0x530000 + i * 512
        u.mem_write(obj + off, struct.pack("<4Q", p, p, 0, p + 256))
    u.emu_start(0x33fac3, 0x3404b6, count=10000, timeout=250000)
    assert u.reg_read(rip) == 0x3404b6 and not any(u.mem_read(status + 8, 4))
    if product == TOPAZ:
        if scalars is not None:
            for k in (0x1d8, 0x1e8, 0x1f8):
                scalars[k], = struct.unpack("<d", u.mem_read(obj + 0x1a7f0 + k, 8))
        assert struct.unpack("<d", u.mem_read(obj + 0x1a9c8, 8))[0] == 500e6
        assert struct.unpack("<d", u.mem_read(obj + 0x1a9d8, 8))[0] == 300e6
        assert struct.unpack("<d", u.mem_read(obj + 0x1a9e8, 8))[0] == 500e6
    out = {}
    for i, (off, name, fmt) in enumerate(VECTORS):
        start, end, err, capacity = struct.unpack("<4Q", u.mem_read(obj + off, 32))
        assert not err and start == 0x530000 + i * 512 and capacity == start + 256
        assert start < end <= capacity
        count = (end - start) // struct.calcsize("<" + fmt)
        out[name] = list(struct.unpack(f"<{count}{fmt}", u.mem_read(start, end - start)))
    # Once the common AI coupling builder has found the product value
    # in the accepted list, inspect the actual translation into the per-input
    # primitive. NI-SCOPE public numeric constants are a different namespace.
    assert out["coupling"] == [10050, 10045]
    out["couplingIDs"] = []
    builder, output = 0x522000, 0x523000
    u.mem_write(builder + 0x108, struct.pack("<Q", output))
    for i in range(2):
        u.mem_write(output, b"\xff" * 4)
        first, = struct.unpack('<Q', u.mem_read(obj + 0x1aa58, 8))
        u.reg_write(rax, first + 4 * i)
        u.reg_write(regid("r15"), builder)
        u.emu_start(0x24c0c2, 0x24c185, count=30, timeout=100000)
        assert u.reg_read(rip) == 0x24c185
        out["couplingIDs"].append(struct.unpack("<I", u.mem_read(output, 4))[0])
    assert out["couplingIDs"] == [0, 1]
    return out


class Inputs(Board):
    def __init__(self):
        super().__init__()
        self.setup_board()
        self.call(7628, self.m, self.status)
        self.bus.update({0x20e5c: 0x41c, 0x20108: 0})
        self.call(11777, self.m + 0x710, self.status)
        self.ch = self.g(self.m + 0x530)
        self.cfg = self.alloc(3 * 0x74 + 16)
        self.desc = self.alloc(0x18)
        self.p(self.desc, self.cfg)
        self.p(self.desc + 8, self.cfg + 3 * 0x74)
        self.p(self.desc + 16, self.cfg + 3 * 0x74)
        self.general = self.alloc(0x200)
        for j in range(3):
            source = self.ch + 0x158 * j + 0x20
            self.u.mem_write(self.cfg + j * 0x74, bytes(self.u.mem_read(source, 0x74)))
        self.ops.clear()

    def apply(self, channel, changes, batch=False):
        assert channel in (0, 1)
        self.ops.clear()
        cfg = self.cfg + 0x74 * channel
        for offset, value in changes.items():
            assert offset in (0, 0x10, 0x14, 0x18, 0x1c, 0x20)
            self.p(cfg + offset, value, 4)
        if batch:
            self.call(7208, self.m + 0x528, self.desc, self.general, self.status)
        else:
            self.call(3579, self.ch + channel * 0x158, cfg, self.general, self.status)
        self.call(3755, self.m + 0x800, self.status)
        self.call(3759, self.m + 0x800, self.status)
        return self.ops.copy()



def mirror(word):
    assert 0 <= word < 1 << 37
    return int(f"{word:037b}"[::-1], 2)


def serial(ops, n):
    writes, timers = [], []
    for action, addr, value in ops:
        if action in ("T", "t"):
            assert value == 2
            timers.append(addr if action == "T" else -addr)
        elif action == "R":
            assert addr == 0x20e58 and value == 1
        else:
            assert action == "W"
            writes.append((addr, value))
    assert len(writes) in (5, 10)
    assert sum(action == "R" for action, _, _ in ops) == len(writes) // 5 * 4
    out = []
    for i in range(0, len(writes), 5):
        data = writes[i:i + 5]
        assert [a for a, _ in data] == [0x20e60, 0x20e5c, 0x20e54, 0x20e5c, 0x20e54]
        hi, lo, cmd, latch, commit = (v for _, v in data)
        assert cmd == 0x0f422410 + (n << 18) and commit == 0x025e0701
        assert hi < 32 and lo < 1 << 32 and latch < 16
        out.append(((hi << 32) | lo, latch))
    return out, timers


def probe(n, changes, batch):
    q = Inputs()
    root = q.g(q.ch + 8)
    slot = root + 0x218 + n * 0x28
    other = root + 0x218 + (1 - n) * 0x28
    assert q.g(slot) == q.g(other) == 0x176d7f1104 and q.g(root + 0x2c0, 1) == 0
    assert q.g(q.cfg + 0x74 * n + 0x20, 4) == 0x8000
    rows = q.apply(n, changes, batch)
    if batch:
        # The general update also touches unrelated FPGA filter state.
        # Compare only the front end. No global settings are replayed.
        rows = [(a, p, v) for a, p, v in rows if a in ("T", "t") or 0x20e54 <= p <= 0x20e60]
    sequence, timers = serial(rows, n)
    word, latch = sequence[-1]
    assert mirror(q.g(slot)) == word and q.g(other) == 0x176d7f1104
    assert q.g(root + 0x2c0, 1) == latch and latch & ~(3 << (2 * n)) == 0
    if changes[0x14] == 50:
        assert len(sequence) == 2 and sequence[0] == (word | 0x01000000, latch)
        assert timers == [2650, -2650, 1000, -1000]
    else:
        assert len(sequence) == 1 and len(timers) == 1
        assert timers[0] in (600, 650, 6650)
    return word, latch >> (2 * n), timers[0]


def observe_only_filter():
    q = Inputs()
    q.apply(0, {0: 14, 0x10: 0, 0x14: 1000000, 0x18: 19, 0x1c: 1})
    slot = q.g(q.ch + 8) + 0x218
    original = q.g(slot)
    for bw, mask in ((6, 0x40), (15, 0x20), (19, 0)):
        assert not q.apply(0, {0x18: bw})
        assert q.g(slot) == original | mask


def main():
    data = (Path(sys.argv[1]) / "files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0").read_bytes()
    assert attributes(data, TOPAZ, True) == {}
    table = attributes(data, TOPAZ)
    control = attributes(data, CONTROL)
    assert table["bandwidthHz"] == [20e6, 175e6, 500e6] and table["bandwidthIDs"] == [6, 15, 19]
    assert control["bandwidthHz"][-1] == 1.5e9 and control["bandwidthIDs"][-1] == 21
    assert table["ohms"] == table["impedanceIDs"] == [50, 1000000]
    assert len(table["rangesVpp"]) == len(table["rangeIDs"]) == 10
    assert table["offset50"][7:] == [0, 0, 0]
    observe_only_filter()
    rows = []
    # Only the seven documented 50 ohm ranges are selectable. The final
    # zero offset entries in the ten-element vector do not extend that set.
    for ohms, offsets, count in ((50, "offset50", 7), (1000000, "offsetHighZ", 10)):
        for i in range(count):
            for mhz, bw in zip([20, 175, 0], table["bandwidthIDs"]):
                if ohms == 1000000 and mhz == 0:
                    # The generic bandwidth vector is filtered through the
                    # Tomic override (trace_bandwidth.py) before k3579.
                    bw = 18
                for ac in table["couplingIDs"]:
                    rid = table["rangeIDs"][i]
                    change = {0: rid, 0x10: ac, 0x14: ohms, 0x18: bw, 0x1c: 1}
                    probes = [probe(n, change, full) for full in (False, True) for n in (0, 1)]
                    assert probes == [probes[0]] * 4
                    word, latch, timer = probes[0]
                    assert latch >> 1 == 1 - ac
                    rows.append([ohms, table["rangesVpp"][i], table[offsets][i],
                                 mhz, ac, rid, bw, word, latch, timer])
    assert len(rows) == 102
    print(json.dumps(dict(product=hex(TOPAZ), expert=EXPERT,
                          fields="ohm Vpp absOffsetV filterMHz ac rangeID bandwidthID wire37 latch timerUS".split(),
                          rows=rows), separators=(",", ":")))


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit("usage: python3 tools/trace_frontend.py NI_LINUX_DIRECTORY")
    main()
