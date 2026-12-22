"""Exercise NI-MRU's Tomic route selection in a local, isolated x86-64 VM.

Pass the directory of pinned Linux .deb packages (NI-SCOPE and NI-MRU).
No OS or PCI access is provided to the emulated module. This checks the
routing graph, not final resource arbitration or an electrical signal.
"""
import argparse
import hashlib
import json
from heapq import heappop, heappush
from io import BytesIO
from pathlib import Path
import struct
import zlib

from elftools.elf.elffile import ELFFile
from unicorn import (
    Uc,
    UC_ARCH_X86,
    UC_MODE_64,
    UC_HOOK_CODE,
    UC_PROT_READ,
    UC_PROT_WRITE,
    UC_PROT_EXEC,
)

from inspect_niscope import inspect_packages, read_pinned_members, require, sha
from trace_dma import regid, rsp, rip, rax, args
from trace_routes import Reader, object_tables, vertices

PACKAGE = "ni-mru-dkms_26.8.0.49403-0+f251_amd64.deb"
KDIR = "usr/src/nimru2k-26.8.0f251/"
MODULE = "469876d4012957200ebe15e0028493ddb4469b3c3e3236d3a29fcd733fc9dfd9"
EXPAND = "nimru2k0001902.isra.0"
TREE = "nimru2k0001098"
FRONTIER = "nimru2k0000900"
NONE = 0xFFFFFFFF
NODES = range(1, 71)
HEAP = 0x3000000
STACK = 0x5901008
STUBS = 0x2800000
RETURN = 0x2F00000
BASE = {i: 0x1000000 + 0x100000 * i for i in (2, 4, 6, 8, 10, 12, 13, 14, 15, 16)}


def module(directory):
    files = read_pinned_members(
        directory,
        {
            PACKAGE: (
                237238,
                "b6f38e8644190589652115b64d271fd6302c158d70cbe43fa0da9bf8060e0a5f",
                {"kernel": KDIR + "nimru2k-bin.o_shipped", "symbols": KDIR + "nimru2k.resyms"},
            )
        },
    )
    require(sha(files["kernel"]) == MODULE, "Unexpected NI-MRU module")
    names = [
        line.split()[1] for line in files["symbols"].decode("ascii").splitlines() if line.strip()
    ]
    elf = ELFFile(BytesIO(files["kernel"]))
    symbols = list(elf.get_section_by_name(".symtab").iter_symbols())
    loc = {s.name: (s["st_shndx"], s["st_value"]) for s in symbols}
    assert (
        loc[EXPAND] == (2, 0x1D6E2) and loc[TREE] == (2, 0x1FE8C) and loc[FRONTIER] == (2, 0x22036)
    )
    # integrateSnapshot, getComponentIdentifier, tGraphState constructor,
    # decompressTopography and decompressComponents in this .resyms order.
    exports = {42: 0x1472, 43: 0x14FE, 45: 0x1640, 53: 0x1B6C, 54: 0x28C4}
    assert all(loc[names[i]] == (4, offset) for i, offset in exports.items())
    return elf, symbols, {i: names[i] for i in exports}


class MRU:
    def __init__(self, directory):
        elf, symbols, self.exports = module(directory)
        self.u = u = Uc(UC_ARCH_X86, UC_MODE_64)
        self.allocs = {}
        self.regs = {}
        self.stubs = {}
        self.heap = HEAP
        self.freed = set()
        indexes = []
        for s in symbols:
            idx = s["st_shndx"]
            if idx == "SHN_UNDEF":
                address = STUBS + 16 * len(self.stubs)
                self.stubs[address] = s.name
            else:
                address = BASE[idx] + s["st_value"]
            indexes.append(address)
            if s.name:
                self.regs[s.name] = address
        # Absolute, PC-relative and direct PLT calls. Unresolved externals
        # trap in stub(). The only emulated services are memory operations.
        for i, a in BASE.items():
            raw = bytearray(elf.get_section(i).data())
            if i in (2, 4, 6, 8, 10):
                for pos, info, delta in struct.iter_unpack("<QQq", elf.get_section(i + 1).data()):
                    dest = indexes[info >> 32] + delta
                    ty = info & 0xFFFFFFFF
                    assert ty in (1, 2, 4, 11)
                    if ty in (2, 4):
                        dest -= a + pos
                    struct.pack_into("<Q" if ty == 1 else "<i", raw, pos, dest)
            access = UC_PROT_READ | (
                UC_PROT_EXEC if i in (2, 4) else UC_PROT_WRITE if i >= 10 else 0
            )
            u.mem_map(a, (len(raw) + 4095) & ~4095, access)
            u.mem_write(a, bytes(raw))
        u.mem_map(HEAP, 0x2A00000, UC_PROT_READ | UC_PROT_WRITE)
        u.mem_map(STUBS, 0x10000, UC_PROT_READ | UC_PROT_EXEC)
        u.mem_write(STUBS, b"\xc3" * 0x10000)
        u.hook_add(UC_HOOK_CODE, self.stub, begin=STUBS, end=STUBS + 0xFFFF)
        self.status = self.alloc(64)

    def word(self, address):
        return self.get(address, 4)

    def alloc(self, n):
        # A monotonic arena gives independent allocations even after free().
        assert 0 <= n <= 0x400000, n
        p = self.heap
        self.allocs[p] = n
        self.heap += (n + 31) & ~15
        assert self.heap < STACK - 0x20000
        return p

    def blob(self, b):
        a = self.alloc(len(b))
        self.u.mem_write(a, b)
        return a

    def put(self, a, v, n=8):
        self.u.mem_write(a, v.to_bytes(n, "little"))

    def get(self, a, n=8):
        return int.from_bytes(self.u.mem_read(a, n), "little")

    def arg(self, i):
        return self.u.reg_read(args[i]) if i < 6 else self.get(self.u.reg_read(rsp) + 8 * (i - 5))

    def cstr(self, p):
        return bytes(self.u.mem_read(p, 1024)).split(b"\x00", 1)[0]

    def stub(self, u, a, *_):
        name = self.stubs[a]
        if name == "__x86_return_thunk":
            return
        if name.startswith("__x86_indirect_thunk_"):
            dest = u.reg_read(regid(name.rsplit("_", 1)[1]))
            u.reg_write(rip, dest)
            return
        x, y, z = [self.arg(i) for i in range(3)]
        if name in ("_Z15_memNewUsingCRTm19tMemAllocationFlagsPi", "nNIKAL100_malloc"):
            value = self.alloc(x)
        elif name in ("_Z10_memDeletePv", "nNIKAL100_free"):
            if x:
                assert x in self.allocs and x not in self.freed, hex(x)
                self.freed.add(x)
            value = 0
        elif name in ("nNIKAL180_memCpy", "nNIKAL180_memMove"):
            assert z < 0x400000
            u.mem_write(x, bytes(u.mem_read(y, z)))
            value = x
        elif name == "nNIKAL240_memSet":
            assert z < 0x400000
            u.mem_write(x, bytes([y & 255]) * z)
            value = x
        elif name == "nNIKAL250_strLen":
            value = len(self.cstr(x))
        else:
            raise AssertionError(
                (name, "caller", hex(self.get(u.reg_read(rsp))), hex(x), hex(y), hex(z))
            )
        u.reg_write(rax, value or 0)

    def call(self, i, *values):
        u = self.u
        fn = self.exports.get(i, i)
        self.put(STACK, RETURN)
        for j, v in enumerate(values):
            if j < 6:
                u.reg_write(args[j], v)
            else:
                self.put(STACK + 8 * (j - 5), v)
        u.reg_write(rsp, STACK)
        u.emu_start(self.regs[fn], RETURN, count=10000000 if i in (53, 54) else 500000)
        assert u.reg_read(rip) == RETURN, hex(u.reg_read(rip))
        return u.reg_read(rax)

    def topology(self, sec):
        # NI-SCOPE k12516 and k12509, including both label dictionaries.
        self.v = self.blob(struct.pack("<I", 0x01004012))
        self.decomp = self.alloc(8)
        token = self.blob(sec[0x3DC20:0x3DC40])
        self.t = self.call(
            53,
            self.v,
            0x3CAE,
            self.blob(sec[0x3DC60 : 0x3DC60 + 0xD3C]),
            0xD3C,
            self.blob(sec[0x3DC40:0x3DC54]),
            5,
            self.blob(struct.pack("<Q", token) * 33),
            self.decomp,
            self.status,
        )
        assert self.t and not self.get(self.status, 4), (hex(self.t), hex(self.get(self.status, 4)))
        self.cstate = self.alloc(8)
        self.c = self.call(
            54,
            self.v,
            0x3D4E,
            self.blob(sec[0x56A20 : 0x56A20 + 0xD22]),
            0xD22,
            self.blob(sec[0x56800 : 0x56800 + 540]),
            135,
            self.cstate,
            self.status,
        )
        assert self.c and not self.get(self.status + 8, 4), (
            hex(self.c),
            hex(self.get(self.status + 8, 4)),
        )
        self.h = self.alloc(144)
        self.call(45, self.h, self.t, 0)
        


def check_tables(x, names, edges, rows, flags):
    """Compare both decoded NI objects with the independent byte parser."""
    word, ptr = x.word, x.get
    t, c, h = x.t, x.c, x.h
    assert (
        word(t + 0x10) == len(names) == 158
        and word(t + 0x1C) == 71
        and word(t + 0x44) == len(rows) == 27
    )
    assert word(h + 0x60) == 27 and word(h + 0x38) == 71
    for i, k in enumerate(names):
        p = ptr(t) + i * 12
        assert x.cstr(ptr(p)).decode("ascii") == k and word(p + 8) == names[k]
    assert ptr(h + 8) == ptr(h) + 71 * 4 and ptr(h + 16) == ptr(h) + 71 * 8
    assert ptr(h + 0x30) == ptr(t + 0x14) and ptr(h + 0x3C) == ptr(t + 0x20)
    for i in NODES:
        node = ptr(t + 8) + i * 32
        key = x.cstr(ptr(node + 8)).decode("ascii")
        assert names[key] == i and flags[i] == word(node)
        assert word(ptr(h + 0x74) + 4 * i) == int(bool(flags[i] & 32))
        initial = 0xFFFFFFFF if word(node) & 32 else 0xFFFFFFFE
        assert word(ptr(h) + 4 * i) == initial and word(ptr(h + 8) + 4 * i) == 0xFFFFFFFF
        assert not word(ptr(h + 16) + 4 * i)
    for off in (0x14, 0x20):
        got = []
        for i in range(71):
            p = ptr(t + off) + 12 * i
            for n in range(word(p + 8)):
                other, tag, row = struct.unpack("<HHH", x.u.mem_read(ptr(p) + 6 * n, 6))
                got.append((i, other, tag, row) if off == 0x14 else (other, i, tag, row))
        assert len(got) == len(edges) and sorted(got) == sorted(edges)
        if off == 0x14:
            assert got == edges

    def action(p):
        n = word(p + 8)
        assert n <= 32
        return [(word(ptr(p) + 8 * i), word(ptr(p) + 8 * i + 4)) for i in range(n)]

    out = x.alloc(16)
    total = 0
    for i, (dest, reset, options) in enumerate(rows):
        p = ptr(t + 0x28) + 44 * i
        d = c + 36 * i
        assert word(p) == i and word(d) == word(p + 8) == dest
        assert word(p + 24) == len(options) == word(d + 16)
        x.call(43, h, i, out, out + 4)
        assert word(p + 4) == word(out) == int(i >= 6)
        assert word(out + 4) == (i if i < 6 else i - 6)
        assert bool(ptr(d + 4)) == bool(reset)
        if reset:
            assert action(ptr(d + 4)) == reset
            total += len(reset)
        for j, ((src, inv), acts) in enumerate(options.items()):
            key = ptr(p + 28) + 8 * j
            cmd = ptr(d + 20) + 20 * j
            assert (word(key), word(key + 4)) == (src, inv) == (word(cmd + 12), word(cmd + 16))
            assert action(cmd) == acts
            total += len(acts)
    assert total == 1177
    return dict(
        aliases=len(names), nodes=len(flags), edges=len(edges), selectors=len(rows), actions=total
    )


class Routes:
    """Fixture for an otherwise unused NI graph and isolated snapshot merges."""

    def __init__(self, x, h):
        self.x = x
        self.h = h
        self.frontier = x.alloc(24)
        x.call(FRONTIER, self.frontier, 71, x.status)
        assert not x.get(x.status, 4)
        self.range = x.blob(struct.pack("<II", 0, 71))
        self.steps = x.alloc(71 * 12)
        self.source = x.alloc(4)
        self.zero = x.alloc(4)
        self.snapshot = x.alloc(27 * 4)
        self.vector = x.blob(
            struct.pack("<3Q", self.snapshot, self.snapshot + 27 * 4, self.snapshot + 27 * 4)
        )
        self.blank = bytes(x.u.mem_read(x.get(h), 71 * 12))

    def reset(self):
        # A failed merge may still replace the choice index. Restore all three arrays.
        self.x.u.mem_write(self.x.get(self.h), self.blank)

    def merge(self, choices):
        x = self.x
        x.u.mem_write(self.snapshot, struct.pack("<27i", *(choices.get(i, -1) for i in range(27))))
        return x.call(42, self.h, self.vector) & 255

    def expand(self, start, end=NONE, back=0):
        x = self.x
        h = self.h
        assert 0 < start < 71 and (0 < end < 71 or end == NONE)
        x.put(self.source, start, 4)
        matrix = x.get(h + (0x3C if back else 0x30))
        # Source list, zero initial cost, reusable frontier, intermediate flags
        # and the current predecessor reservations. No resource callbacks.
        x.call(
            EXPAND,
            matrix,
            71,
            self.range,
            2,
            self.source,
            1,
            self.zero,
            self.steps,
            self.frontier,
            x.get(h + 0x74),
            x.status,
            end,
            x.get(h),
            back,
            1,
        )
        assert not x.get(x.status, 4)

    def search(self, start, end, back=0):
        if back:
            start, end = end, start
        self.expand(start, end, back)
        return self.read(start, end, back)

    def read(self, start, end, back=0):
        x = self.x
        h = self.h
        matrix = x.get(h + (0x3C if back else 0x30))
        cost = x.get(self.steps + end * 12 + 4, 4)
        if cost == 0xFFFFFFFF:
            return None
        links = []
        cursor = end
        path = [end]
        while cursor != start:
            pos = self.steps + cursor * 12
            prev = x.get(pos, 4)
            slot = x.get(pos + 8, 4)
            assert prev > 0 and prev < 71 and prev not in path
            entry = matrix + prev * 12
            assert slot < x.get(entry + 8, 4)
            node, f, row = struct.unpack("<3H", x.u.mem_read(x.get(entry) + 6 * slot, 6))
            assert node == cursor
            links.append((row, f))
            cursor = prev
            path.append(prev)
        if not back:
            links.reverse()
            path.reverse()
        assert cost == sum(f for _, f in links)
        return (path, cost, links)

    def tree(self, a, targets):
        """NI 1098 -> 1902 -> 1444, including path reconstruction and the result tree."""
        x, h = self.x, self.h
        ptr, word = x.get, x.word

        def pack(v):
            buf = x.blob(struct.pack("<%dI" % len(v), *v))
            return x.blob(struct.pack("<3Q", len(v), len(v), buf))

        def unpack(pos):
            size = ptr(pos + 8)
            assert 0 <= size < 71
            return [word(ptr(pos + 16) + 4 * i) for i in range(size)]

        mesh = x.alloc(224)
        x.put(mesh, x.t)
        x.put(mesh + 0x78, ptr(h))
        x.put(mesh + 0x98, 71, 4)
        x.put(mesh + 0xC0, ptr(h + 16))
        out = x.alloc(32)
        x.call(TREE, pack([a]), pack([0]), pack(targets), mesh, out, x.status)
        assert word(x.status + 8) == 0
        rec = {}

        def gather(p):
            if not p:
                return
            b = word(p + 0x18)
            assert b in targets and b not in rec
            rec[b] = (unpack(p + 0x38)[::-1], word(p + 0x50), unpack(p + 0x20)[::-1])
            gather(ptr(p + 8))
            gather(ptr(p + 16))

        gather(ptr(out + 8))
        return rec


def distances(edges, through, d=None, s=None):
    """Independent single-source Dijkstra with an optional fixed input d <- s."""
    all_edges = {
        i: [(v, w) for a, v, w, _ in edges if a == i and (v != d or a == s)] for i in NODES
    }

    def forward(a):
        todo = [(0, a)]
        best = [NONE] * 71
        best[a] = 0
        while todo:
            fee, y = heappop(todo)
            if fee != best[y] or (y != a and y not in through):
                continue
            for v, w in all_edges[y]:
                if best[v] > fee + w:
                    best[v] = fee + w
                    heappush(todo, (fee + w, v))
        return best

    return [None] + [forward(i) for i in NODES]


def visit(p, edges, through):
    fwd = {}
    found = differences = 0
    direct = 0
    cost = distances(edges, through)
    unrestricted = distances(edges, set(NODES))
    wanted = set(edges)
    for back in (0, 1):
        for i in NODES:
            p.expand(i, back=back)
            for j in NODES:
                if i == j:
                    continue
                route = p.read(i, j, back)
                a, b = (j, i) if back else (i, j)
                if route:
                    path, _, parts = route
                    assert path[0] == a and path[-1] == b
                    for (u, v), (n, w) in zip(zip(path, path[1:]), parts):
                        assert (u, v, w, n) in wanted, (u, v, w, n)
                assert (route[1] if route else NONE) == cost[a][b], (a, b, back, route, cost[a][b])
                if not back:
                    fwd[a, b] = route
                    found += int(bool(route))
                    direct += int(bool(route) and len(route[0]) == 2)
                else:
                    differences += int(fwd[a, b] != route)
    assert (len(fwd), found, direct, differences) == (4830, 847, 433, 0)
    for i in NODES:
        targets = [j for j in NODES if i != j]
        p.reset()
        actual = p.tree(i, targets)
        expected = {}
        for j in targets:
            if fwd[i, j]:
                nodes, weight, links = fwd[i, j]
                expected[j] = (nodes, weight, [selector for selector, _ in links])
        assert actual == expected
    p.reset()
    false = sum(cost[i][j] == NONE and unrestricted[i][j] != NONE for i, j in fwd)
    wrong = sum(cost[i][j] != NONE and cost[i][j] != unrestricted[i][j] for i, j in fwd)
    assert (false, wrong) == (307, 155)
    return dict(
        pairs=len(fwd),
        reachable=found,
        direct=direct,
        through=len(through),
        falsePathsWithoutIntermediateFilter=false,
        wrongCostsWithoutIntermediateFilter=wrong,
    )


def merges(p, rows):
    x, h = p.x, p.h
    ptr = x.get
    total = same = different = conflicts = 0

    def key(i):
        return x.get(ptr(h) + i * 4, 4)

    def refs(i):
        return x.get(ptr(h + 16) + i * 4, 4)

    def setting(i):
        return x.get(ptr(h + 8) + i * 4, 4)

    for row, (d, reset, items) in enumerate(rows):
        for i, (s, inv) in enumerate(items):
            p.reset()
            assert p.merge({row: i}) == 1 and key(d) == s and refs(d) == 1 and setting(d) == i
            for j, (second, sign) in enumerate(items):
                p.reset()
                assert p.merge({row: i}) == 1
                r = p.merge({row: j})
                assert (
                    r == int(s == second) and key(d) == s and setting(d) == j and refs(d) == 1 + r
                ), (row, i, j, r, key(d), setting(d), refs(d))
                total += 1
                if not r:
                    conflicts += 1
                elif inv != sign:
                    different += 1
                else:
                    same += 1
    p.reset()
    assert (total, same, different, conflicts) == (11103, 437, 8, 10658)
    return dict(
        pairs=total,
        sameOption=same,
        oppositeInversionSameSource=different,
        sourceConflict=conflicts,
    )


def occupied(p, edges, through, rows):
    """Every one-selector snapshot, all pairs, both NI search directions."""

    def costs(i, back):
        p.expand(i, back=back)
        return struct.unpack("<213I", p.x.u.mem_read(p.steps, 71 * 12))[1::3]

    def check(d, s):
        expected = distances(edges, through, d, s)
        for a in NODES:
            f = costs(a, 0)
            r = costs(a, 1)
            assert tuple(expected[a][1:]) == f[1:]
            assert tuple(v[a] for v in expected[1:]) == r[1:]
        return expected

    base = check(None, None)
    blocked = kept = longer = cases = 0
    hist = hashlib.sha256()
    for row, (d, reset, items) in enumerate(rows):
        for j, (s, inv) in enumerate(items):
            p.reset()
            assert p.merge({row: j}) == 1
            graph = check(d, s)
            for i in NODES:
                hist.update(struct.pack("<70I", *graph[i][1:]))
                for k in NODES:
                    if k == i or base[i][k] == NONE:
                        continue
                    if graph[i][k] == NONE:
                        blocked += 1
                    elif graph[i][k] == base[i][k]:
                        kept += 1
                    else:
                        longer += 1
            cases += 1
    p.reset()
    assert (cases, kept, longer, blocked) == (437, 341561, 493, 28085)
    return dict(
        settings=cases,
        pairs=cases * 70 * 69,
        unchangedCost=kept,
        higherCost=longer,
        blocked=blocked,
        costMatrixSHA256=hist.hexdigest(),
    )


def examples(p, names, rows):
    """Selected signal paths for the front panel, shared start and internal tests."""
    labels = {i: min((key for key, num in names.items() if num == i), key=len) for i in NODES}
    labels.update({2: "PXI_Trig0", 54: "PXI_Clk10"})
    result = []

    def run(src, dst, choice=None):
        p.reset()
        rowInfo = None
        if choice is not None:
            row, s = choice
            assert p.merge({row: list(rows[row][2]).index((s, 0))}) == 1
            rowInfo = dict(selector=row, source=labels[s])
        selected = p.search(src, dst)
        assert p.search(src, dst, 1) == selected
        tree = p.tree(src, [dst])
        nodes, cost, links = selected or ([], None, [])
        selectors = [k for k, _ in links]
        assert tree == ({dst: (nodes, cost, selectors)} if selected else {})
        result.append(
            dict(
                source=labels[src],
                destination=labels[dst],
                inUse=rowInfo,
                nodes=nodes,
                selectors=selectors,
                cost=cost,
            )
        )

    for source in (36, 51):
        for target in (13, 40):
            run(source, target)
    for source, target in (
        (13, 40),
        (12, 40),
        (40, 2),
        (2, 40),
        (2, 39),
        (39, 2),
        (57, 39),
        (60, 40),
        (41, 43),
        (41, 40),
        (45, 61),
        (45, 13),
        (10, 45),
        (10, 46),
        (10, 11),
        (46, 11),
        (54, 46),
        (47, 46),
    ):
        run(source, target)
    for target, row, source in ((13, 7, 51), (40, 7, 51), (40, 20, 51), (40, 20, 63), (40, 20, 36)):
        run(36, target, (row, source))
    p.reset()
    return result


def fixture(directory):
    """Construct and cross-check both Tomic objects before any routing tests."""
    if not __debug__:
        raise RuntimeError("NI-MRU verification requires Python assertions")
    x = MRU(directory)
    raw = inspect_packages(directory)["driver"]
    names, edges, rows = object_tables(raw)
    sec = ELFFile(BytesIO(raw)).get_section_by_name(".rodata").data()
    aliases, flags = vertices(Reader(zlib.decompress(sec[0x3DC60 : 0x3DC60 + 0xD3C])))
    assert names == aliases
    through = {i for i, flag in flags.items() if flag & 32}
    x.topology(sec)
    tables = check_tables(x, names, edges, rows, flags)
    return x, names, edges, rows, through, tables


def trace(directory):
    x, names, edges, rows, through, tables = fixture(directory)
    p = Routes(x, x.h)
    return dict(
        hardwareAccess=False,
        arbitrationTested=False,
        package=PACKAGE,
        kernelSHA256=MODULE,
        tables=tables,
        empty=visit(p, edges, through),
        merges=merges(p, rows),
        examples=examples(p, names, rows),
        occupied=occupied(p, edges, through, rows),
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    print(json.dumps(trace(parser.parse_args().directory), indent=2))
