"""NI-SCOPE 26.8 virtual graph for the two-input Tomic TRIG connector.

The pinned expert and runtime run in a private Unicorn address space. Replace
framework callbacks, input requests and calibration reads. No OS, hardware,
or DMA methods are exposed to the emulated code.
"""
from collections import Counter, defaultdict
from elftools.elf.elffile import ELFFile
import io
import struct

from calibration_map import AC, DC, HIGH_Z, Entry, layout
from trace_calibration import Expert, Runtime, TOPAZ, STACK, regid, rip
from trace_edge_levels import bits, fp
from trace_frontend import VECTORS, attributes
from trace_frontend_binding import Cap
from trace_trigger_binding import Routing


class AuxAliases(Runtime):
    def resolved(self, u, addr, *args):
        node = u.reg_read(regid("r12"))
        if self.get(node + 0x340, 4):
            assert self.get(node + 0x340, 4) == 1 and self.get(node + 0x258, 4) == 0
            key = node + 0x348
            src = self.pending.key
            assert self.get(key + 8, 4) == src.field and self.get(key + 0x38, 4) == 2
            pair = (self.get(key + 0xA8, 4), self.get(key + 0x50, 4))
            self.visited.append(pair)
            self.stats[(src.mode, src.coupling, src.ohm, pair)] += 1
            return
        self.paths[(self.pending.key.mode, self.pending.key.coupling, self.pending.key.ohm)].add(
            tuple(self.visited)
        )
        self.visited.clear()
        # Aliases and canonical rows can reuse a node. Verify the previous
        # probe's sentinel and restore the default before checking the next key.
        if node in self.seen:
            prior, expected = self.seen[node]
            assert self.get(node + 0x1D8, 4) == prior
            self.put(node + 0x1D8, expected, 4)
        self.seen[node] = self.sentinel, self.get(node + 0x1D8, 4)
        return super().resolved(u, addr, *args)


def aliases(directory, blob):
    spec = Expert(blob).make(TOPAZ, True)
    lib = directory / "files/usr/lib/x86_64-linux-gnu/libnihsdru.so.26.8.0"
    model = AuxAliases(lib.read_bytes())
    model.generate(spec)
    model.stats = Counter()
    model.paths = defaultdict(set)
    model.visited = []
    model.seen = {}
    values = []
    # The 11 -> 10 alias is a control case. The two-input planner only
    # consumes the rows selected by modes 0 and 4.
    for mode in (0, 4, 11):
        canonical = 10 if mode == 11 else 0
        requests = [
            Entry(e.key._replace(mode=mode, coupling=c), e.offset, e.tag)
            for e in layout()
            if e.key.channel == 2 and e.key.mode == canonical and e.key.field in (11, 12, 13)
            for c in ((DC, AC) if e.key.ohm == HIGH_Z else (e.key.coupling,))
        ]
        assert len(requests) == 342
        values.extend(requests)
    assert model.lookup(values) == 1026 and not model.visited
    for (mode, coupling, z), paths in model.paths.items():
        target = (10 if mode == 11 else 0, DC if z == HIGH_Z else coupling)
        assert paths == {() if target == (mode, coupling) else (target,)}
    assert len(model.paths) == 12 and sum(model.stats.values()) == 783
    return dict(queries=len(values), aliases=sum(model.stats.values()), unique=len(model.seen))


def product(q, blob):
    # Run the two-channel expert constructor, omitting common framework and
    # notification setup. Supply the known PCI product to the descriptor copy.
    elf = ELFFile(io.BytesIO(blob))
    names = [
        sym.name
        for sym in elf.get_section_by_name(".dynsym").iter_symbols()
        if sym.entry.st_value == 0x384C90
    ]
    assert names == ["_ZN10nNIHSDE10021tTomic2ChDeviceExpertC1Ev"]
    assert blob[0x3B8748:0x3B875C] == "TRIG\0".encode("utf-32-le")
    q.instrument = q.allocate(0x2A500)
    p = q.instrument
    for h in (0x1CA9E0, 0x19CF80, 0x351BC0):
        q.hook(h, lambda *_: q.ret())
    q.hook(0x384CE8, lambda u, *_: u.reg_write(rip, 0x384CED))
    q.call(0x384C90, p)
    assert (q.get(p + 0xCE0, 4), q.get(p + 0xCE8, 4), q.get(p + 0x4BC0)) == (3, 4, 0x4A15C0)
    q.put(p + 0x60, TOPAZ, 4)
    s = STACK - 0x300
    for a, v in [("rsp", s), ("rbp", p), ("r13", 0), ("r14", 0)]:
        q.u.reg_write(regid(a), v)
    q.run(0x1CCFDE, 0x1CD06F, 42)
    assert (q.get(s + 0x158, 4), q.get(s + 0x160, 4), q.get(s + 0x164, 4)) == (TOPAZ, 3, 4)
    return q.get(s + 0x160, 4)


def unlisted(blob):
    # Deliberately omit the third analog path. This returns the catch-all
    # source code 8, which must not stand in for an actual TRIG input.
    q = Routing(blob)
    q.routed(("0", "1"))
    q.select("TRIG", True, HIGH_Z, DC, 0x27F6)
    assert q.get(q.settings + 0x3BC, 4) == q.updated[0x16BD0] == 8
    assert q.get(q.settings + 0x3C4, 4) == 1
    return 8


class ThirdCap(Cap):
    def __init__(self, blob):
        super().__init__(blob)
        # Preserve the channel vector stride and its two output bindings.
        self.connect(3)
        self.select(2)
        scalars = {}
        table = attributes(blob, TOPAZ, scalars=scalars)
        for offset, name, fmt in VECTORS:
            raw = struct.pack("<" + fmt * len(table[name]), *table[name])
            ptr = self.allocate(len(raw))
            self.u.mem_write(ptr, raw)
            for j in range(4):
                self.put(
                    self.params + offset - 0x1A7F0 + j * 8, [ptr, ptr + len(raw), 0, ptr + len(raw)][j]
                )
        assert scalars == {0x1D8: 500e6, 0x1E8: 300e6, 0x1F8: 500e6}
        for pos, hz in scalars.items():
            self.put(self.params + pos, bits(hz))
        self.put(self.params + 0x300, 3, 4)

        self.hook(0x37F2C0, self.allocated)
        scales = Routing(blob)
        scales.attributes(3)
        assert fp(scales.get(scales.params + 0x2A0)) == 2.5
        self.put(self.params + 0x2A0, scales.get(scales.params + 0x2A0))
        self.put(self.obj + 0xD0, 1, 4)
        self.put(self.obj + 0x168, 2, 4)
        # The dispatcher sets this same flag and source on the Inputs graph.
        self.put(self.obj + 0x188, 1, 4)
        self.table = self.allocate(0x40)
        self.call(0x339EC0, self.obj, 3, self.table, self.status)
        t = self.table
        self.start = self.get(t + 8)
        self.dual = self.allocate(0x40)

    def use(self, mode):
        assert mode in (0, 4)
        first = self.start + (56 if mode == 4 else 0)
        assert self.get(first + 8, 4) == mode
        self.put(self.dual + 8, first)
        self.put(self.dual + 16, first + 56)
        self.put(self.dual + 32, first + 56)
        self.put(self.dual + 40, 1, 4)

    def proxy(self, u, addr, *args):
        v = self.arg(0)
        if v in self.getters and self.getters[v] == 0x160 and addr == 0x600020:
            return self.ret(self.dual)
        return super().proxy(u, addr, *args)

    def ext(self, u, addr, *args):
        name = self.proxies[addr]
        if name in ("memcpy", "memmove"):
            return self.copy(u, addr)
        if "tEEPromIDpLE" in name:
            a = self.arg(0)
            assert not self.tags[a].keys() & self.tags[self.arg(1)].keys()
            self.tags[a] = {**self.tags[a], **self.tags[self.arg(1)]}
            return self.ret(a)
        if "create" in name and "Identifier" in name:
            kind = name.split("create")[1].split("Identifier")[0]
            if kind in ("Impedance", "Range", "Bandwidth"):
                self.tags[self.arg(0)] = {kind: fp(u.reg_read(regid("xmm0")) & 0xFFFFFFFFFFFFFFFF)}
                return self.ret(self.arg(0))
        return super().ext(u, addr, *args)

    def read(self, caller, method):
        assert caller == 0x170
        if method == 0xD0:
            self.reads.append(self.tags[self.arg(1)])
            self.u.reg_write(regid("xmm0"), struct.unpack("<I", struct.pack("<f", self.range))[0])
            self.ret()
        else:
            super().read(caller, method)

    def profile(self, ohm, ac, mode, span, word):
        self.use(mode)
        self.range = span
        self.compensation = word
        self.writes, self.reads, self.tags = {}, [], {}
        for off, v in [
            (0x120, float(ohm)),
            (0xE8, -0.5),
            (0xF8, 0.5),
            (0x100, 1.0),
            (0x128, 1e7),
            (0x1A0, 0),
            (0x1A8, 0),
            (0x190, float(ohm)),
            (0x160, 0),
            (0x180, AC if ac else DC),
            (0x140, 0),
            (0x118, 0),
            (0x170, 0),
            (0x148, 0),
            (0x110, 0),
            (0x138, 0),
            (0x178, 0),
            (0x198, 0),
        ]:
            self.dep_value(off, v)
        self.call(0x35CFE0, self.obj, self.status)
        mv, band = (5000, 500) if ohm == 50 else (10000, 300)
        assert self.reads == [
            dict(
                field=12,
                Bandwidth=band * 1e6,
                Channel=2,
                Impedance=float(ohm),
                AdcMode=mode,
                Coupling=AC if ac else DC,
                Range=mv / 1000.0,
            ),
            dict(field=7, Channel=2, Range=50.0 if ohm == 50 else 10.0),
        ]
        assert self.get(self.inputs + 0xE8, 4) == (10 if ohm == 50 else 7)
        assert self.get(self.inputs + 0xF0, 4) == word
        assert fp(self.writes[0x140]) == fp(self.writes[0x118]) == mv / 1000.0
        assert fp(self.writes[0x148]) == fp(self.writes[0x110]) == span
        assert fp(self.writes[0xE8]) == -mv / 2000.0 and fp(self.writes[0xF8]) == mv / 2000.0
        return fp(self.writes[0x118]), fp(self.writes[0x110])


class BoundRange(Routing):
    # Defer scale registration until all channel vector nodes exist.
    def hook(self, start, method, end=None):
        if start == 0x295150:
            self.blocked = True
            return super().hook(start, lambda *args: self.ret() if self.blocked else None)
        return super().hook(start, method, end)

    def proxy(self, u, addr, *args):
        this = self.arg(0)
        if (
            this in self.outputs
            and addr == 0x600020
            and self.arg(1) != self.status
            and self.arg(2) == self.status
            and self.outputs[this] in (0x17940, 0x17A10, 0x17C70, 0x17D40, 0x19510, 0x19440)
        ):
            key = self.outputs[this]
            value = self.get(self.arg(1), 4 if key == 0x19440 else 8)
            self.updated[key] = value
            self.put(this + 8, value)
            return self.ret()
        return super().proxy(u, addr, *args)

    def connect(self):
        self.routed(("0", "1", "TRIG"))
        self.blocked = False
        self.scale = self.root + 0x6368
        for idx in (0x110, 0x130, 0x150, 0x170, 0x190, 0x1C0):
            p = self.allocate(24)
            for off in (0, 8, 24):
                self.put(self.scale + idx + off, p + (24 if off else 0))
        for i, ch in enumerate((self.graph + 0x6000, self.graph + 0x10000, self.graph + 0x18A00)):
            self.put(self.get(self.graph + 0x30) + 8 * i, ch)
            for off in (0x4238, 0x4308, 0x4578, 0x4648, 0x4718, 0x1BD8):
                self.put(ch + off, self.access)
        self.call(
            0x295150, self.scale, self.params, self.graph, self.params, self.settings, 0, 0, self.status
        )


class LinkedRange(BoundRange):
    def proxy(self, u, addr, *args):
        this = self.arg(0)
        if this in self.outputs and addr == 0x600050:
            return self.ret(0)
        if (
            this in self.outputs
            and addr == 0x600020
            and self.arg(1) != self.status
            and self.arg(2) == self.status
        ):
            key = self.outputs[this]
            if key in (0x16D60, 0x16BD0, 0x41D8, 0x42D8, 0x43D8):
                value = self.get(self.arg(1), 4)
                self.updated[key] = value
                self.put(this + 8, value, 4)
                if key != 0x16BD0 and key != 0x16D60:
                    self.writes[{0x41D8: 0xF0, 0x42D8: 0x1B0, 0x43D8: 0x1A0}[key]] = value
                return self.ret()
        return super().proxy(u, addr, *args)

    # Keep the profile values published by the actual NI source and range
    # controllers. Treat the independent expected values only as assertions.
    def dep_value(self, pos, x):
        if pos == 0x1B8:
            return super().dep_value(pos, x)
        p = self.get(self.obj + pos)
        key = self.outputs[p]
        if pos in (0x100, 0x120, 0x130, 0x128, 0x138, 0x140, 0xE0, 0x1D0):
            assert self.get(p + 8, 8 if isinstance(x, float) else 4) == (
                bits(x) if isinstance(x, float) else self.filt if pos == 0x1D0 else x
            ), (hex(pos), hex(key), x)
        elif pos == 0xF0 and x:
            assert self.get(p + 8, 4) == x
        else:
            self.put(p + 8, bits(x) if isinstance(x, float) else x)

    def compute(self, term, ac, rising, span, scale, requested, offset, level, levels, width):
        self.filt = 10045 if ac else 10050
        self.u.mem_write(self.settings, b"\xcd" * 0x700)
        for vec, num in zip(
            (0x110, 0x130, 0x150, 0x170, 0x190, 0x1C0), (span, scale, requested, offset, 0, 1.0)
        ):
            addr = self.get(self.get(self.scale + vec) + 16)
            self.put(addr + 8, bits(num) if isinstance(num, float) else num)
        self.route("TRIG", rising, term, self.filt)
        self.call(0x2931C0, self.scale, self.status)
        assert self.get(self.status + 8, 4) == 0
        for key, h in [(0x16BD0, 2), (0x16C98, 2), (0x16D60, int(rising))]:
            assert self.updated[key] == h
        lo, hi = self.evaluate(
            2,
            rising,
            scale,
            0.0 if ac else offset,
            level,
            True,
            span,
            0.0 if ac else requested,
            levels,
            width_v=width,
        )
        assert struct.unpack("<9I", self.u.mem_read(self.settings + 0x3A8, 36)) == (
            lo,
            hi,
            2,
            int(rising),
            2,
            2,
            0xCDCDCDCD,
            0,
            ac + 1,
        )
        assert self.get(self.settings + 0x3EC, 4) == (1 if term == 50 else 2)
        return lo, hi
