"""Verify NI's bounded Topaz event setup against a virtual bus.

Reads the four pinned .deb files in the directory passed as the only
argument. Requires Unicorn 2 and pyelftools. This is an offline analysis
tool only. No OS, PCI, interrupt or IOMMU code is called. Mock values are
not observations from the Mac or evidence that a device transferred data.
"""
from inspect_niscope import inspect_packages
import json
from unicorn import UC_HOOK_MEM_WRITE
import sys, struct, io, hashlib
from pathlib import Path
from elftools.elf.elffile import ELFFile
from unicorn import (
    Uc,
    UC_ARCH_X86,
    UC_MODE_64,
    UC_HOOK_CODE,
    UC_PROT_READ,
    UC_PROT_EXEC,
    UC_PROT_WRITE,
)
from unicorn import x86_const as reg
from functools import lru_cache
from collections import deque


def regid(r):
    return getattr(reg, "UC_X86_REG_" + r.upper())


args = list(map(regid, ("rdi", "rsi", "rdx", "rcx", "r8", "r9")))
rip, rsp, rax = map(regid, ("rip", "rsp", "rax"))


def k(i):
    return f"nihsdrk{i:07}" if isinstance(i, int) else i


fmt = {1: "<B", 2: "<H", 4: "<I", 8: "<Q"}
base = {
    2: 0x1000000,
    4: 0x1400000,
    6: 0x1500000,
    10: 0x1600000,
    12: 0x1700000,
    13: 0x1800000,
    14: 0x1804000,
}
EXIT = 0x3000000
STACK = 0x27FE008
RAM = 0x2000000
STUB = 0x1900000


@lru_cache(None)
def image():
    raw = inspect_packages(Path(sys.argv[1]))["driver"]
    assert (
        hashlib.sha256(raw).hexdigest()
        == "13cf33b14dc17a37854b0f3b0b893a7d1e9dae2d1b1271d60c4f06adb120ecfe"
    )
    f = ELFFile(io.BytesIO(raw))
    syms = {}
    indexes = []
    order = {}
    ends = {}
    unsupported = {}
    for sym in f.get_section(15).iter_symbols():
        name = sym.name
        section = sym["st_shndx"]
        ptr = base.get(section, 0) + sym["st_value"]
        if section == "SHN_UNDEF":
            ptr = STUB + 8 * len(unsupported)
            unsupported[ptr] = name
        indexes.append(ptr)
        if name and section in (2, 4, 6):
            order[ptr] = name
            ends[ptr] = ptr + sym["st_size"]
            syms[name] = ptr
    parts = {}
    for sec in [2, 4, 6]:
        data = bytearray(f.get_section(sec).data())
        for offset, info, delta in struct.iter_unpack(
            "<QQq", f.get_section(sec + 1).data()
        ):
            value = indexes[info >> 32] + delta
            what = info & 0xFFFFFFFF
            assert what in (1, 2, 4, 11)
            if what == 1:
                struct.pack_into("<Q", data, offset, value)
            else:
                struct.pack_into(
                    "<I",
                    data,
                    offset,
                    (value - (base[sec] + offset if what in (2, 4) else 0))
                    & 0xFFFFFFFF,
                )
        parts[sec] = bytes(data)
    return parts, syms, unsupported, order, ends


class VirtualScope:
    def __init__(self, verbose=False):
        self.u = u = Uc(UC_ARCH_X86, UC_MODE_64)
        parts, self.syms, self.ext, self.names, self.ends = image()
        self.ops = []
        self.trace = deque(maxlen=6)
        self.show = verbose
        self.handlers = {}
        self.bus = {}
        self.heap = RAM + 0x50000
        for i, b in parts.items():
            u.mem_map(
                base[i],
                (len(b) + 4095) & ~4095,
                UC_PROT_READ | (UC_PROT_EXEC if i != 6 else 0),
            )
            u.mem_write(base[i], b)
        u.mem_map(STUB, 0x10000, UC_PROT_READ | UC_PROT_EXEC)
        u.mem_map(RAM, 0x800000, UC_PROT_READ | UC_PROT_WRITE)
        u.hook_add(UC_HOOK_CODE, self.step)
        self.status = RAM + 0x100
        self.io = RAM + 0x800
        self.dsf = RAM + 0x1000
        self.ser = RAM + 0x9100
        self.pll = RAM + 0x9200
        self.clk = RAM + 0x9400
        self.dummy = RAM + 0x9600
        self.p(self.io, self.io + 0x100)
        self.p(self.io + 0x168, STUB + 0x8000)
        self.p(self.io + 0x1B8, STUB + 0x8008)
        self.handlers[STUB + 0x8000] = self.write
        self.handlers[STUB + 0x8008] = self.read
        for s in (11622, 11623, 12094, 15708):
            self.hook(s, lambda: 0)

    def p(self, ptr, num, size=8):
        self.u.mem_write(ptr, struct.pack(fmt[size], num & ((1 << (8 * size)) - 1)))

    def g(self, ptr, size=8):
        return struct.unpack(fmt[size], self.u.mem_read(ptr, size))[0]

    def alloc(self, n=0x100):
        # The legacy fixture heap ends before the emulator stack. Map one
        # separate non-executable range for the 8 MiB virtual allocations.
        if n in (7040256, 7077888, 7864576, 7929856):
            addr = 0x4000000
            self.u.mem_map(addr, 8 << 20, UC_PROT_READ | UC_PROT_WRITE)
            return addr
        a = self.heap
        self.heap += (n + 31) & ~31
        if self.heap >= RAM + 0x700000:
            raise RuntimeError("RAM exhausted")
        return a

    def hook(self, num, fn):
        self.handlers[self.syms[k(num)]] = fn

    def arg(self, n):
        return (
            self.u.reg_read(args[n])
            if n < len(args)
            else self.g(self.u.reg_read(rsp) + (n - 5) * 8)
        )

    def log(self, *a):
        self.ops.append(a)

    def ret(self, result):
        u = self.u
        sp = u.reg_read(rsp)
        u.reg_write(rax, result or 0)
        u.reg_write(rsp, sp + 8)
        u.reg_write(rip, self.g(sp))

    def step(self, u, addr, size, _):
        if addr in self.names:
            self.trace.append(self.names[addr])
            if self.show:
                print(self.names[addr], *(hex(self.arg(i)) for i in range(6)))
        if addr in self.handlers:
            self.ret(self.handlers[addr]())
        elif STUB <= addr < STUB + 0x10000:
            name = self.ext.get(addr, "?")
            if name == "__x86_return_thunk":
                self.ret(u.reg_read(rax))
            elif name.startswith("__x86_indirect_thunk_"):
                u.reg_write(rip, u.reg_read(regid(name.rsplit("_", 1)[1])))
            else:
                raise RuntimeError("unsupported external " + name)

    def call(self, num, *params):
        u = self.u
        u.reg_write(rsp, STACK)
        self.p(STACK, EXIT)
        for r, v in zip(args, params):
            u.reg_write(r, v)
        for i, v in enumerate(params[6:]):
            self.p(STACK + 8 * (i + 1), v)
        try:
            u.emu_start(self.syms[k(num)], EXIT, timeout=3000000, count=350000)
            assert u.reg_read(rip) == EXIT, "run did not reach return"
            assert self.g(self.status + 8, 4) == 0, "unexpected status"
            return u.reg_read(rax)
        except Exception:
            print("stopped", hex(u.reg_read(rip)), list(self.trace))
            raise


class DMA(VirtualScope):
    def __init__(self):
        super().__init__()
        self.mapped = RAM + 0x100000
        self.u.hook_add(
            UC_HOOK_MEM_WRITE, self.watch, begin=self.mapped, end=self.mapped + 0x3FFFF
        )
        self.factory = self.alloc(0x50)
        self.handler = self.alloc()
        self.vtable = self.alloc()
        self.p(self.handler, self.vtable)
        for off, fn in [
            (0x30, self.copybar),
            (0x48, lambda: 0),
            (0x60, lambda: self.mapped + 0x20000),
        ]:
            self.p(self.vtable + off, STUB + 0x9000 + off)
            self.handlers[STUB + 0x9000 + off] = fn
        self.regs = self.alloc(0x1100)
        self.p(self.factory + 8, self.handler)
        self.p(self.factory + 0x10, self.dummy)
        self.p(self.factory + 0x18, self.regs)
        self.p(self.factory + 0x20, 4, 4)
        self.p(self.factory + 0x24, 1, 4)
        self.p(self.factory + 0x28, 512, 4)
        self.p(self.factory + 0x2C, 16, 4)
        self.p(self.factory + 0x30, 256, 4)
        self.p(self.factory + 0x34, 0x2000, 4)
        self.bus = {0xC: 0x50489030, 0x1C: 0x2000, 0x24800: 0x400, 0x26800: 0x400}
        self.count = 0
        for stub, name in self.ext.items():
            if "getResolutionTimeUnit" in name:
                self.handlers[stub] = lambda: 2
            if "getResolutionValue" in name:
                self.handlers[stub] = lambda: 1
            if "getCounterValue" in name:
                self.handlers[stub] = self.counter
            if "tTimerUtility7convert" in name:
                self.handlers[stub] = lambda: self.arg(0)
            if "memoryRead32" in name:
                self.handlers[stub] = self.nread
            if "memoryWrite32" in name:
                self.handlers[stub] = self.nwrite
        self.hook(19108, lambda: self.alloc(self.arg(0)))
        self.hook(11555, lambda: 0)
        self.hook(5596, lambda: 0)
        self.hook(291, self.sgl)
        self.call(10744, self.regs, self.io, 14, self.status)
        self.ops.clear()

    def counter(self):
        self.count += 1
        return self.count

    def copybar(self):
        self.p(self.arg(0), self.mapped)
        self.p(self.arg(0) + 8, 0x40000)

    def sgl(self):
        assert self.arg(2) == 512
        desc = self.alloc(40)
        self.p(self.arg(0) + 0x10, desc)
        self.p(desc, 32, 4)
        self.p(desc + 24, 0x123410000)

    def watch(self, u, access, address, size, value, data):
        self.log("w" + str(size), address - self.mapped, value)

    def nread(self):
        a = self.arg(0) - self.mapped
        self.log("r", a, self.bus[a])
        return self.bus[a]

    def nwrite(self):
        a = self.arg(0) - self.mapped
        self.log("w", a, self.arg(1) & 0xFFFFFFFF)
        return 0

    def read(self):
        assert self.arg(0) == self.io and self.arg(1) == 14
        a = 0x20000 + self.arg(2)
        self.log("R", a, self.bus[a])
        return self.bus[a]

    def write(self):
        assert self.arg(0) == self.io and self.arg(1) == 14
        a = 0x20000 + self.arg(2)
        self.log("W", a, self.arg(3) & 0xFFFFFFFF)
        return 0

    def init(self, t):
        self.channel = self.call(11339, self.factory, t, self.status)
        assert self.g(self.channel + 0x10 + 0x1C, 4) == {0: 1, 4: 2}[t]
        self.p(self.channel + 0x160, 16384, 4)

    def invoke(self, n):
        self.call(n, self.channel, self.status)


class TDC(DMA):
    def prime(self, tdc=True):
        self.init(4)
        ts = self.alloc(0x200)
        cfg = self.alloc(0x200)
        self.t = ts
        self.p(cfg + 4, int(tdc), 4)
        self.p(cfg + 0x18, 1)
        self.p(ts + 0x10, self.channel)
        self.p(ts + 0x18, 2, 4)
        self.p(ts + 0xD0, 100000)
        state = self.alloc()
        self.p(ts + 0xD8, state)
        self.p(state + 0x28, self.channel)
        lock = self.alloc()
        self.p(ts + 0xE0, lock)
        self.p(lock + 0x10, self.dummy)
        tab = self.alloc()
        self.p(self.dummy, tab)
        self.p(tab + 0x10, STUB + 0x9800)
        self.handlers[STUB + 0x9800] = lambda: 0
        self.hook(1055, lambda: 0)
        self.hook(11492, lambda: 0)
        self.handlers[self.syms[k(11283) + ".part.0"]] = self.fake
        self.hook(13088, lambda: 0)
        self.buf = self.alloc(1024)
        for s, n in self.ext.items():
            if "getPointerEPi" in n or "getPageLockedPointer" in n:
                self.handlers[s] = lambda: self.buf
            elif n.startswith("_b4cbe67d"):
                self.handlers[s] = self.create
            elif "getBlockSize" in n:
                self.handlers[s] = lambda: self.n
        self.call(8847, ts, cfg, self.alloc(), self.status)
        assert (
            self.g(self.status + 8, 4) == 0
            and self.n == 8 * (4 + tdc)
            and self.g(ts + 0x70) == self.n
        )
        self.call(8846, ts, self.status)
        assert self.g(self.status + 8, 4) == 0
        self.invoke(11298)

    def create(self):
        self.n = self.arg(1)
        self.p(self.arg(0), 3, 4)

    def fake(self):
        assert self.arg(1) == self.n
        self.p(self.channel + 0x160, self.n, 4)


def route_writes():
    """Execute k1140's two direct BAR writes outside the channel constructor.

    The Tomic constructor (k1131) calls k1140. Enter immediately after the
    last k6718 call, with a successful status and shadow service object.
    The parent destructor, resource allocations and actual BAR are excluded.
    """

    class Route(VirtualScope):
        def write(self):
            assert self.arg(0) == self.io and self.arg(1) == 0
            assert self.arg(4) == 0x40000000
            self.log("W", self.arg(2), self.arg(3))

        def read(self):
            raise AssertionError("unexpected read of BAR")

    q = Route()
    driver, service, table = q.alloc(0x600), q.alloc(), q.alloc()
    q.p(driver + 0xE0, service)
    q.p(service, table)
    q.p(table + 0x28, STUB + 0x9100)

    def io_interface():
        assert q.arg(0) == service and q.arg(1) == q.status
        return q.io

    q.handlers[STUB + 0x9100] = io_interface
    q.u.reg_write(regid("rbx"), driver)
    q.u.reg_write(regid("r12"), q.status)
    q.u.reg_write(rsp, STACK)
    entry = q.syms[k(1140)]
    stop = entry + 0x8CB
    assert entry == base[2] + 0xC8290
    assert q.syms[k(1131)] == base[2] + 0xD0A00
    site = q.syms[k(1131)] + 0xC1
    opcode, disp = struct.unpack("<Bi", q.u.mem_read(site, 5))
    assert opcode == 0xE8 and site + 5 + disp == entry
    q.u.emu_start(entry + 0x83D, stop, timeout=1000000, count=128)
    assert q.u.reg_read(rip) == stop and q.g(driver + 0x540, 4) == 1
    assert q.ops == [("W", 0x24904, 0x1000), ("W", 0x26904, 0x2000)]
    return [
        dict(op=op, bar=0, offset=hex(a), value=hex(v), engine=v >> 12)
        for op, a, v in q.ops
    ]


def decode_events(words):
    """Run the NI tag initializer, demultiplexer and type-specific reader.

    Substitute the bytes-ready/hardware status only. The parser consumes
    the same 64-bit little-endian words returned by DriverKit.
    """
    q = DMA()
    q.u.mem_map(base[13], 0x4000, UC_PROT_READ | UC_PROT_WRITE)
    q.call(117)
    q.hook(677, lambda: 1)
    q.hook(15231, lambda: 1)
    decoded = []
    for raw in words:
        t, buf, dest = q.alloc(0x200), q.alloc(), q.alloc()
        q.p(buf, raw)
        q.p(t + 0x58, buf)
        q.p(t + 0x60, buf + 0x100)
        q.p(t + 0xD8, q.alloc())
        q.p(t + 0x80, dest)
        q.p(t + 0x88, dest + 0x60)
        q.p(t + 0x108, 1, 4)
        q.call(8844, t, q.alloc(), q.status)
        counters = [q.g(t + 0xA0 + i * 8) for i in range(6)]
        assert sum(counters) == 1
        slot = counters.index(1)
        label = q.g(base[13] + 0xF00 + slot * 8)
        name = bytes(q.u.mem_read(label, 40)).split(b"\0")[0].decode()
        output, index = q.alloc(), q.alloc()
        for i in range(6):
            status = q.call(8849, t, i, index, output, q.status)
            assert (status == 0) == (i == slot)
            if status == 0:
                data = q.g(output)
                assert data == raw & ((1 << 61) - 1)
        decoded.append(
            dict(word=hex(raw), tag=raw >> 61, slot=slot, label=name, value61=str(data))
        )
    return decoded


def verify_decoder():
    patterns = [(tag << 61) + 0x010203040506 for tag in range(8)]
    checks = decode_events(patterns + [0x200000003ADAB745, 0x20000006CF391D6B])
    assert [r["slot"] for r in checks] == [0, 0, 3, 4, 5, 2, 0, 1, 0, 0]
    return dict(testTags=checks[:8], v24A=checks[8:])


def verify(tdc):
    q = TDC()
    q.prime(tdc)
    n = 40 if tdc else 32
    expected = [
        ("W", 0x26818, 16),
        ("r", 12, 0x50489030),
        ("r", 28, 0x2000),
        ("w", 0x2254, 1),
        ("w", 0x2258, 2),
        ("w", 0x2254, 2),
        ("W", 0x26800, 1),
        ("W", 0x26800, 512),
        ("R", 0x26800, 1024),
        ("R", 0x26800, 1024),
        ("W", 0x26800, 4),
        ("W", 0x26800, 0),
        ("w8", 0x2248, 0x123410000),
        ("w", 0x2250, 32),
        ("w", 0x2258, 5),
        ("W", 0x26800, 256),
        ("w8", 0x2290, n + 1),
        ("w", 0x2258, 1 << 25),
        ("W", 0x26810, n),
        ("W", 0x26800, 0),
        ("W", 0x26800, 512),
        ("R", 0x26800, 1024),
        ("R", 0x26800, 1024),
        ("W", 0x26800, 4),
        ("W", 0x26800, 0),
        ("w", 0x2258, 2),
    ]
    if q.ops != expected:
        raise ValueError("unexpected NI stream trace: " + repr(q.ops))
    return dict(
        tdc=tdc,
        engine=2,
        role=4,
        records=1,
        bytes=n,
        operations=[
            dict(op=op.upper(), offset=hex(a), value=hex(v)) for op, a, v in q.ops
        ],
    )


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 2:
        sys.exit("Usage: python3 tools/trace_dma.py build/ni-linux (without -O)")
    print(
        json.dumps(
            dict(
                virtual=True,
                routes=route_writes(),
                decoder=verify_decoder(),
                results=[verify(True), verify(False)],
            ),
            indent=2,
        )
    )
