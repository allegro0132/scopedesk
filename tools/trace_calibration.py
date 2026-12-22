"""Verify the PXIe-5160 logical calibration layout on a virtual x86 CPU.

Only the local, pinned Linux libraries supply instructions and constants.
Model the product selection, then pass its result to the runtime constructor.
The only external stubs are bounded private allocation and string/memory
operations. This never opens a board or requires a calibration image.
"""
from collections import Counter
from hashlib import sha256
import io
import json
from pathlib import Path
import struct
import sys

from elftools.elf.elffile import ELFFile
from unicorn import (
    Uc, UC_ARCH_X86, UC_MODE_64, UC_PROT_READ, UC_PROT_WRITE, UC_PROT_EXEC,
    UC_HOOK_CODE,
)
from calibration_map import Entry, Key, FIELD_TAGS, SECTIONS, LOGICAL_BYTES, layout, verify
from trace_dma import regid, args, rax, rsp, rip
from trace_frontend import EXPERT, TOPAZ, CONTROL

RUNTIME = "3947ab95d5ce6f1b5d1cfcbe021d22df6c73c115149cc30277cb7fee6aba3ccf"
RAM, HEAP, STACK, EXIT = 0x1000000, 0x1100000, 0x8fff008, 0xa000000
FORMATS = {1: "<B", 2: "<H", 4: "<I", 8: "<Q"}
READ_EXEC = UC_PROT_READ | UC_PROT_EXEC
READ_WRITE = UC_PROT_READ | UC_PROT_WRITE


class Machine:
    def __init__(self, blob, expected):
        if sha256(blob).hexdigest() != expected:
            raise ValueError("unknown NI binary or version")
        self.u = Uc(UC_ARCH_X86, UC_MODE_64)
        self.u.mem_map(RAM, 0x8000000, READ_WRITE)
        self.obj = RAM
        self.status = RAM + 0x4000
        self.heap = HEAP
        self.stats = Counter()

    def hook(self, start, method, end=None):
        self.u.hook_add(UC_HOOK_CODE, method, begin=start, end=end or start)

    def get(self, ptr, size=8):
        return struct.unpack(FORMATS[size], self.u.mem_read(ptr, size))[0]

    def put(self, ptr, value, size=8):
        self.u.mem_write(ptr, struct.pack(FORMATS[size], value))

    def arg(self, n):
        return self.u.reg_read(args[n])

    def ret(self, result=0):
        sp = self.u.reg_read(rsp)
        self.u.reg_write(rax, result)
        self.u.reg_write(rsp, sp + 8)
        self.u.reg_write(rip, self.get(sp))

    def allocate(self, size):
        assert 0 <= size <= 0x100000
        ptr = self.heap
        self.heap += (max(1, size) + 31) & ~31
        assert self.heap < STACK - 0x20000
        return ptr

    def allocated(self, u, addr, *_):
        if addr in (0x16a300, 0x16a4b0, 0x37f450):
            self.ret()  # private bump allocator, no reuse
        else:
            self.ret(self.allocate(self.arg(0)))

    def copy(self, u, addr, *_, fill=False):
        dst, src, n = (self.arg(i) for i in range(3))
        assert n <= 0x100000 and RAM <= dst <= STACK - n
        if n:
            data = bytes([src & 0xff]) * n if fill else bytes(u.mem_read(src, n))
            u.mem_write(dst, data)
        self.ret(dst)

    def run(self, start, stop, count=1000):
        u = self.u
        u.emu_start(start, stop, timeout=120000000, count=count)
        assert u.reg_read(rip) == stop and self.get(self.status + 8, 4) == 0

    def call(self, fn, *values):
        self.u.reg_write(rsp, STACK)
        self.put(STACK, EXIT)
        for r, value in zip(args, values):
            self.u.reg_write(r, value)
        for j, value in enumerate(values[6:], 1):
            self.put(STACK + 8 * j, value)
        self.run(fn, EXIT, count=500000000)


class Expert(Machine):
    def __init__(self, blob):
        super().__init__(blob, EXPERT)
        for base in (0x14f000, 0x344000, 0x37f000, 0x384000):
            self.u.mem_map(base, 4096, READ_EXEC)
            self.u.mem_write(base, blob[base:base + 4096])
        self.u.mem_map(0x390000, 0x40000, UC_PROT_READ)
        self.u.mem_write(0x390000, blob[0x390000:0x3d0000])
        for addr in (0x37f440, 0x37f450, 0x37f2c0):
            self.hook(addr, self.allocated)
        self.hook(0x14f260, self.copy)
        self.hook(0x14f1e0, self.constructor)
        self.result = None

    def constructor(self, u, addr, *_):
        assert self.result is None
        sp = u.reg_read(rsp)
        assert self.get(sp) == 0x3445ee and self.get(sp + 16) == self.status
        assert all(self.arg(i) == 0 for i in range(2, 6))
        vec = self.arg(1)
        data, end = self.get(vec), self.get(vec + 8)
        assert end - data == 24 and self.get(vec + 24) >= end
        assert self.get(vec + 16, 1) == 0
        bands = struct.unpack("<3d", u.mem_read(data, 24))
        raw_float = u.reg_read(regid("xmm0")) & 0xffffffff
        self.result = bands, raw_float, self.get(sp + 8, 4)
        self.ret(self.arg(0))

    def make(self, product, two_channel):
        u = self.u
        # Execute the constructor's model discriminator only. Base classes
        # have no role in this computation and are intentionally skipped.
        u.reg_write(regid("rbx"), self.obj)
        if two_channel:
            self.run(0x384d49, 0x384d4e)
            self.run(0x34499b, 0x34499e)
            self.run(0x344a62, 0x344a69)
        else:
            self.run(0x384ba7, 0x384bb1)
        assert self.get(self.obj + 0xce0, 4) == (3 if two_channel else 4)
        self.put(self.obj + 0x60, product, 4)
        self.call(0x344460, self.obj, self.status)
        bands, raw_float, flag = self.result
        assert bands == (20e6, 175e6, 500e6 if product == TOPAZ else 1500e6)
        assert raw_float == struct.unpack("<I", struct.pack("<f", 2.5e11))[0]
        assert flag == int(two_channel)
        return self.result

class Runtime(Machine):
    def __init__(self, blob):
        super().__init__(blob, RUNTIME)
        for start, end, perm in [(0x70000, 0x186000, READ_EXEC),
                                 (0x186000, 0x1fe000, UC_PROT_READ),
                                 (0x1fe000, 0x204000, READ_WRITE)]:
            self.u.mem_map(start, end - start, perm)
            self.u.mem_write(start, blob[start:min(end, 0x2013c0)])
        elf = ELFFile(io.BytesIO(blob))
        reloc = elf.get_section_by_name(".rela.plt")
        dyn = elf.get_section(reloc["sh_link"])
        self.plt = {}
        for i, rel in enumerate(reloc.iter_relocations()):
            sym = dyn.get_symbol(rel["r_info_sym"])
            self.plt[0x7b030 + 16 * i] = (sym.name, sym["st_value"])
        self.hook(0x7b020, self.extern, 0x7d3cf)
        for entry in (0x16a310, 0x16a4a0, 0x16a4b0, 0x16a2f0, 0x16a300):
            self.hook(entry, self.allocated)
        self.hook(0x95540, self.typed)
        self.hook(0x978a0, self.checksum)
        self.fields = []
        self.sections = []

    def extern(self, u, addr, *_):
        name, target = self.plt[addr]
        if target:
            u.reg_write(rip, target)
        elif name in ("wcsnrtombs", "mbsnrtowcs"):
            dst, pp, n, room = (self.arg(i) for i in range(4))
            src = self.get(pp)
            w, h = (4, 1) if name == "wcsnrtombs" else (1, 4)
            count = min(n, room) if dst else n
            assert count <= 4096
            text = bytearray()
            for j in range(count):
                v = self.get(src + j * w, w)
                assert v < 128
                if not v:
                    break
                text.extend(v.to_bytes(h, "little"))
            used = len(text) // h
            if dst:
                self.put(pp, 0 if used < count else src + used * w)
                if used < count:
                    text.extend(bytes(h))
                if text:
                    u.mem_write(dst, bytes(text))
            self.ret(used)
        elif name == "strlen":
            self.ret(bytes(u.mem_read(self.arg(0), 512)).index(0))
        elif name in ("memset", "memmove", "memcpy"):
            self.copy(u, addr, fill=name == "memset")
        else:
            raise RuntimeError(f"unexpected external call {name}")

    def checksum(self, u, addr, *_):
        assert self.arg(0) == self.obj and self.arg(3) == 2
        assert self.get(self.arg(1) + 8, 4) == 82 + len(self.sections)
        self.sections.append(self.arg(2))

    def typed(self, u, addr, *_):
        obj, key, offset, desc = (self.arg(i) for i in range(4))
        assert obj == self.obj and self.get(key + 0x18, 1) == 1
        field = self.get(key + 8, 4)
        self.stats[field] += 1
        if field not in FIELD_TAGS:
            return
        size, width, tag = struct.unpack("<III", u.mem_read(desc + 0x70, 12))
        assert size == width == 4 and offset <= LOGICAL_BYTES - width
        # Validity flags are set by tEEPromID's individual setters.
        dims = {}
        for pos, fmt in ((0x20, "I"), (0x28, "d"), (0x38, "I"), (0x40, "d"),
                         (0x50, "I"), (0x58, "d"), (0x68, "I"), (0x70, "I"),
                         (0x78, "I"), (0x80, "I"), (0x88, "d"), (0x98, "I"),
                         (0xa0, "I"), (0xa8, "I"), (0xb0, "I")):
            n = struct.calcsize("<" + fmt)
            if self.get(key + pos + n, 1):
                dims[pos], = struct.unpack("<" + fmt, u.mem_read(key + pos, n))
        if field == 135:
            assert set(dims) == {0x38}
            model = Key(field, dims[0x38])
        else:
            assert set(dims) == {0x38, 0x28, 0x40, 0x50, 0x58, 0xa8}
            ohms, hz, volts = dims[0x40], dims[0x28], dims[0x58]
            mv = round(volts * 1000)
            assert ohms == int(ohms) and hz % 1e6 == 0 and mv / 1000 == volts
            model = Key(field, dims[0x38], dims[0xa8], int(ohms),
                        dims[0x50], int(hz / 1e6), mv)
        self.fields.append(Entry(model, offset, tag))

    def resolved(self, u, addr, *_):
        # The runtime reached a matched tree node after checking both
        # directions of tEEPromID::operator<. Validate the actual result.
        node = u.reg_read(regid("r12"))
        e = self.pending
        assert e is not None and not self.get(node + 0x340, 4)
        assert self.get(node + 0x258, 4) == e.offset
        assert self.get(node + 0x268, 4) == (85 if 130 <= e.key.field < 135 else 87)
        assert self.get(node + 0x250, 4) == e.tag
        self.matches += 1
        self.pending = None
        # Populate one isolated virtual RAM value, never any device image.
        expected = 0
        if e.key.field in (11, 130, 133):
            expected = 0x7fff
        elif e.key.field in (12, 131, 134):
            expected, = struct.unpack("<I", struct.pack("<f", e.key.range_mv / 1000))
        assert self.get(node + 0x1d8, 4) == expected
        self.put(node + 0x1d8, self.sentinel, 4)

    def lookup(self, entries):
        self.matches = 0
        self.hook(0x941aa, self.resolved)
        key = self.allocate(0xb8)
        pair = self.allocate(24)
        value = self.allocate(8)
        self.put(pair + 8, pair + 16)
        self.u.mem_write(pair + 16, b"field\0")
        for e in reversed(entries):
            k = e.key
            self.put(pair, k.field, 4)
            self.call(0x16eee0, key, pair)
            dims = [(0x16d710, k.channel)]
            if k.field != 135:
                dims += [(0x16d870, k.mode), (0x16d6f0, float(k.ohm)), (0x16d790, k.coupling),
                         (0x16d6d0, k.bandwidth_mhz * 1e6), (0x16d730, k.range_mv / 1000)]
            for setter, x in dims:
                self.u.mem_write(value, struct.pack("<d" if isinstance(x, float) else "<I", x))
                self.call(setter, key, value, self.status)
            # Fill and recover a unique sentinel at the point of lookup.
            slot = {1: 0x98, 7: 0xd0, 4: 0xb8}[e.tag]
            self.sentinel = (0x3f800000 if e.tag == 7 else 0x20000000) + e.offset
            self.pending = e
            self.call(self.get(self.get(self.obj) + slot), self.obj, key, self.status)
            result = self.u.reg_read(regid("xmm0") if e.tag == 7 else rax)
            assert self.pending is None and (result & 0xffffffff) == self.sentinel
        assert self.matches == len(entries)
        return self.matches

    def generate(self, spec):
        bands, raw_float, flag = spec
        vec = self.allocate(0x20)
        data = self.allocate(24)
        self.u.mem_write(data, struct.pack("<3d", *bands))
        for i, val in enumerate([data, data + 24, data + 24]):
            self.put(vec + 8 * i, val)
        self.u.reg_write(regid("xmm0"), raw_float)
        self.call(0x173530, self.obj, vec, 0, 0, 0, 0, flag, self.status)
        assert self.get(self.obj + 0xc, 4) == LOGICAL_BYTES
        assert self.get(self.obj + 0x100, 4) == flag
        assert self.get(self.obj) == 0x1e3380 and self.get(0x1e3398) == 0x1317f0
        self.call(0x1317f0, self.obj, self.status)
        assert tuple(self.sections) == SECTIONS
        assert sum(self.stats.values()) == 3713
        return self.fields


def main(directory):
    root = directory / "files/usr/lib/x86_64-linux-gnu"
    expert = (root / "libnihsdeu.so.26.8.0").read_bytes()
    runtime = (root / "libnihsdru.so.26.8.0").read_bytes()
    target = Expert(expert).make(TOPAZ, True)
    reference = Expert(expert).make(TOPAZ, False)
    assert Expert(expert).make(CONTROL, True)[0] != target[0]
    def evaluate(spec):
        model = Runtime(runtime)
        fields = model.generate(spec)
        two = bool(spec[2])
        info = verify(fields, two)
        # Issue independently constructed, reverse-order keys. This pass
        # exercises lookup and typed access after registration is complete.
        info["readBack"] = model.lookup(list(layout(two)))
        return fields, info

    fields, info = evaluate(target)
    other, comparison = evaluate(reference)
    changed = [(a, b) for a, b in zip(fields, other) if a != b]
    assert len(changed) == 345
    for a, b in changed:
        assert a.key.mode == 4 and a.key.channel == 1 and b.key.channel == 2
        assert a.key._replace(channel=2) == b.key and a.offset == b.offset
    print(json.dumps(dict(product=hex(TOPAZ), twoChannel=info, reference=comparison,
                          changed=len(changed), sections=SECTIONS), sort_keys=True))


if __name__ == "__main__":
    if len(sys.argv) != 2 or not __debug__:
        sys.exit("usage: python3 tools/trace_calibration.py NI_LINUX_DIRECTORY")
    main(Path(sys.argv[1]))
