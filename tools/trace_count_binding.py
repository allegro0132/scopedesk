"""NI-SCOPE 26.8. Follow the two-input timebase and record length into Topaz.

All runs are confined to Unicorn. Attribute propagation, converter clock, trigger
source, memory allocation, hardware status and kernel transfer are fixtures.
The expert itself publishes the number of enabled inputs and writes the ADC,
clock multiplier and samples-per-tick fields. No physical device is opened.
"""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import re
import struct

from trace_calibration import Machine, READ_EXEC
from trace_probe_route import DMF
from trace_rate_chain import LinkedRate, Board, SPAN, RATIOS, dmf_ids, fp
from trace_segmented import layout
from trace_fetch import Settings


def attributes(root):
    """Resolve the otherwise private pretrigger attribute using its registration name."""
    header = (root / "files/usr/include/niScope.h").read_text(encoding="latin1")
    assert len(re.findall(
        r"^#define\s+NISCOPE_ATTR_HORZ_RECORD_LENGTH\s+IVISCOPE_ATTR_HORZ_RECORD_LENGTH"
        r"\s*//\s*1250008\s*\(0x1312d8\),\s*ViInt32,", header, re.M
    )) == 1
    data = (root / "files/usr/lib/x86_64-linux-gnu/libniscopedmf2u.so.26.8.0").read_bytes()
    m = Machine(data, DMF)
    for page in (0xC2000, 0xDE000):
        m.u.mem_map(page, 4096, READ_EXEC)
        m.u.mem_write(page, data[page:page + 4096])
    m.run(0xC23EE, 0xC23F8)
    assert m.arg(2) == 0x10C953
    m.run(0xC2430, 0xC2437)
    assert data[m.arg(1):].partition(b"\0")[0] == b"NISCOPE_ATTR_DMF_TRIG_REF_PRETRIG_SAMPLES"
    for start, stop, args in (
        (0xDE0B2, 0xDE0CD, [0x10C953, 0x1445, 1, 1]),
        (0xDEECA, 0xDEEE5, [0x1312D8, 0x1310, 1, 3]),
    ):
        m.run(start, stop)
        assert [m.arg(i) for i in range(1, 5)] == args


class RecordRate(LinkedRate):
    def calculate_rate(self):
        # Include the NI attribute publisher around the rate builder. This sets
        # the three values consumed by the downstream size and averaging clients.
        assert self.get(self.obj) == 0x4A5EC8
        assert [self.get(0x4A5EC8 + x) for x in (0x58, 0x60, 0x68)] == [
            0x27C3C0, 0x35FA10, 0x35EFF0
        ]
        self.call(0x27C3C0, self.obj, self.status)

    def proxy(self, u, addr, *rest):
        p = self.arg(0)
        tag = self.getters.get(p)
        if tag == 0x170 and addr == 0x600028:
            assert self.arg(1) == self.status
            return self.ret(p + 8)
        if tag == 0x148 and addr == 0x600020 and self.arg(2) == self.status:
            assert self.arg(1) == self.outRate
            self.writes[tag] = self.get(self.outRate)
            self.put(p + 8, self.writes[tag])
            return self.ret()
        return super().proxy(u, addr, *rest)

    def bind_sizes(self):
        bank = self.bank
        # Identify both accessors before replacing the property store.
        self.piece(0x1BCA3A, 0x1BCA4C, r14=bank)
        assert (self.arg(0), self.arg(1)) == (0x1445, bank + 0x2D78)
        self.piece(0x1BC31B, 0x1BC325, rax=bank)
        assert self.get(bank + 0x1948 + 8, 4) == 0x1310
        for start, end, ctor, field, accessor, vtable in (
            (0x19D4E8, 0x19D4EF, 0x19BB7A, 0x19BBB2, 0x2E68, 0x45E2A0),
            (0x19D234, 0x19D23B, 0x19C81E, 0x19C856, 0x1A40, 0x45E700),
        ):
            self.piece(start, end, r14=bank)
            self.piece(ctor, field, rbx=self.arg(0))
            assert self.get(bank + accessor) == vtable
        self.put(self.obj, 0x4A5EC8)
        self.put(self.get(self.obj + 0x170) + 8, 0x28DB, 4)
        clock = self.obj
        self.size_object = self.obj = self.parent + 0x8820
        self.put(self.obj, 0x4A76C8)
        assert self.get(0x4A76C8 + 0x58) == 0x272660
        assert self.get(0x4A76C8 + 0x60) == 0x374590
        nodes = {
            0xE0: 0x2E68, 0xE8: 0x1A40, 0xF0: 0x176E0, 0xF8: 0x177A8,
            0x100: 0x182F0, 0x108: 0x1A390, 0x110: 0x155B0, 0x138: 0x17FD0,
            0x130: 0x17F08, 0x140: 0x18160, 0x148: 0x183B8, 0x168: 0xA3A0,
            0x170: 0x167E8, 0x178: 0x172E8, 0x180: 0x580,
        }
        for slot, node in nodes.items():
            if bank + node not in self.ports:
                self.ports[bank + node] = self.pin(0x2000 + slot)
                self.put(bank + node, self.access)
        # Two disabled auxiliary clients. No auxiliary posttrigger padding.
        aux = self.allocate(16)
        self.put(bank + 0x50, aux)
        for i in range(2):
            p = self.allocate(0x1500)
            self.put(aux + 8*i, p)
            for offset, tag in ((0xF0, 0x4000), (0x1270, 0x4010)):
                self.ports[p + offset] = self.pin(tag + i)
                self.put(p + offset, self.access)
        meta = self.allocate(24)
        self.put(self.params + 0x18, meta)
        self.put(meta + 8, 2, 4)
        self.vector(0x188, 0x3000)
        self.vector(0x1A8, 0x3100)
        self.piece(0x3568CB, 0x35690E, rbx=self.parent, r12=self.params, r13=bank,
                   r14=self.settings, r15=self.status, rbp=self.ratebase)
        for slot, node in nodes.items():
            assert self.get(self.obj + slot) == self.ports[bank + node]
        assert [self.get(self.obj + s) for s in (0x118, 0x120, 0x128)] == [
            self.settings + 0x1D4, self.settings + 0x1D0, self.ratebase + 0xF8
        ]
        for dest, source in ((0x130, 0x150), (0x138, 0x1C8), (0x170, 0x1B8), (0x178, 0x148)):
            assert self.get(self.obj + dest) == self.get(clock + source)
        for slot, value in ((0x110, 0), (0x168, 0), (0x180, 1)):
            self.put(self.get(self.obj + slot) + 8, value)
        self.obj = clock

    def counts(self, requested, flag, pre, length):
        assert 0 < pre < length <= 0x7FFFFFFF
        ratio, _, w = self.issue(requested, 3, flag)
        assert w[0x6E0] == 2
        assert fp(w[0x148]) == 2.5e9 / requested
        assert w[0x140] == ratio and w[0x150] == 3000 * flag
        assert self.get(self.ratebase + 0x140, 4) == w[0x150]
        for slot, value in ((0xE0, pre), (0xE8, length)):
            self.put(self.get(self.size_object + slot) + 8, value)
        # Pre-fill the two destinations to detect accidental reuse between programs.
        self.put(self.settings + 0x1D0, 0xFFFFFFFFFFFFFFFF)
        self.call(0x272660, self.size_object, self.status)
        assert self.get(self.status + 8, 4) == 0
        assert [w[x] for x in (0x20F0, 0x20F8, 0x2100)] == [pre, length-pre, pre]
        assert self.get(self.ratebase + 0xF8, 4) == pre
        image = bytes(self.u.mem_read(self.settings + 0x1D0, 8))
        assert struct.unpack("<II", image) == (length-pre, pre)
        assert w[0x6E8] == self.get(self.settings + 0x6C, 4)
        return image, ratio, w[0x6E8], w[0x400] + w[0x401]


# Accessor on the ADC builder, corresponding data member on the complete
# settings object. The link to 0x2D8 belongs to the user-mode settings.
MODE_FIELDS = {
    0xF0: 0x21C, 0xF8: 0x220, 0x108: 0x280, 0x110: 0x6C, 0x118: 0x2C8,
    0x120: 0x2CC, 0x128: 0x70, 0x130: 0x74,
}


class Mapped(RecordRate):
    def ext(self, u, addr, *rest):
        if self.proxies[addr] == "_Z15_memNewUsingCRTm19tMemAllocationFlagsPi":
            return self.ret(self.allocate(self.arg(0)))
        return super().ext(u, addr, *rest)

    def no_label(self, *_):
        # Names of the reference properties have no effect on their storage.
        self.u.mem_write(self.arg(0), bytes(32))
        self.ret()

    def proxy(self, u, addr, *rest):
        # Both interfaces access the same converter table in this fixture.
        if self.getters.get(self.arg(0)) == 0x1E0 and addr == 0x600020 and self.arg(1) == self.status:
            return self.ret(self.selected)
        return super().proxy(u, addr, *rest)

    def bind_mode(self):
        self.hook(0x1B3090, self.no_label)
        kernel = self.allocate(0x7DA0)
        user = self.allocate(0x5EA8)
        # Run the reference constructors through the last field used here.
        # Hardware timing is a subobject at +0x1B0. Its accessor table starts
        # at +0x1AD0 in the kernel reference object, not in the settings.
        self.piece(0x2D5B90, 0x2D5BF5, rdi=kernel, rsi=self.settings)
        self.piece(0x2256F1, 0x2256F8, rbx=self.parent, r14=kernel)
        self.piece(0x2D8B70, 0x2D8BD1, rdi=user, rsi=self.ratebase)
        self.piece(0x225748, 0x22574F, rbx=self.parent, r14=user)
        for node, slot in ((0x15AC0, 0xE8), (0x1A6C0, 0xE0)):
            self.put(self.bank + node, self.access)
            self.ports[self.bank + node] = self.get(self.mode + slot)
        rows = self.allocate(16)
        self.put(self.bank + 0x30, rows)
        for i in range(2):
            base = self.allocate(0x1300)
            self.put(rows + 8*i, base)
            self.put(base + 0x12C8, self.access)
            self.ports[base + 0x12C8] = self.get(self.enable + 8*i)
        prior = self.obj
        self.active = self.obj = self.parent + 0x7F20
        self.put(self.active, 0x4A61C0)
        self.vector(0xE0, 0x4950, self.active)
        self.piece(0x35DFA0, 0x35E0CE, rdi=self.active, rsi=self.params,
                   rdx=self.bank, rcx=self.status)
        self.obj = self.mode = self.parent + 0x6B38
        self.put(self.mode, 0x4A5F50)
        self.vector(0x138, 0x4970, self.mode)
        self.piece(0x348C20, 0x348C5A, rdi=self.parent, rsi=self.params,
                   rdx=self.bank, rcx=self.settings, r8=self.status)
        self.obj = prior
        assert self.get(self.mode + 0xE0) == self.get(self.active + 0x100)
        for i in range(2):
            for actor, slot in ((self.active, 0xE0), (self.mode, 0x138)):
                assert self.get(self.get(actor + slot) + 8*i) == self.get(self.enable + 8*i)
        for slot, field in {**MODE_FIELDS, 0x100: 0x2D8}.items():
            writer = self.get(self.mode + slot)
            link = self.get(writer + 16)
            base = self.ratebase if slot == 0x100 else self.settings
            assert self.get(link + 8) == base + field
            assert self.get(writer) == (0x47A290 if field == 0x6C else 0x47AF10)
            if field == 0x220:
                assert link + 0xB8 == kernel + 0x2808
                assert self.get(self.get(writer) + 0x20) == 0x1E6400

    def active_inputs(self):
        fn = self.get(self.get(self.active) + 0x58)
        assert fn == 0x356E90
        self.call(fn, self.active, self.status)

    def program(self, requested, flag, pre, length):
        # Poison every output, including the ones expected to be zero.
        for off in MODE_FIELDS.values():
            self.put(self.settings + off, 0xFFFFFFFF, 4)
        self.put(self.ratebase + 0x2D8, 0xFFFFFFFF, 4)
        result = self.counts(requested, flag, pre, length)
        paired = requested == 1 or bool(flag)
        assert result[1] == (requested if paired else requested // 2)
        fields = {off: self.get(self.settings + off, 4) for off in MODE_FIELDS.values()}
        assert list(fields.values()) == [32, 16 if paired else 8, 1 if paired else 2,
                                          4 if paired else 0, 0, 2, 1, 0]
        assert self.get(self.ratebase + 0x2D8, 4) == int(paired)
        return result, fields


def setup(result, fields, sizes, *, records=2, comparator=False, board=None):
    """Transfer expert counts, divider and converter fields to the NI kernel fixture."""
    ticks = fields[0x220]
    image, divide, mode, cores = result
    assert cores == ((0, 2) if mode == 0 else (0, 1, 2, 3))
    assert mode in (0, 4) and ticks in (8, 16) and records in (1, 2, 4, 8)
    q = Board() if board is None else board
    q.initialize()
    q.slot_bytes = (2 * SPAN) // records
    q.section()
    for off, value in ((0, divide), (4, int(comparator))):
        q.p(q.tcfg + off, value, 4)
    q.p(q.tcfg + 0x20, int.from_bytes(image, "little"))
    q.p(q.tcfg + 0x18, records)
    q.p(q.tcfg + 0x110, 4112)
    q.p(q.b + 0x3C0, 0, 4)
    q.p(q.b + 0xC0 + 3*20 + 8, int(comparator), 4)
    if comparator:
        q.p(q.tcfg + 8, 171, 4)
        q.p(q.tcfg + 12, 73, 4)
        q.p(q.b + 0xC0 + 3*20 + 12, 1, 4)
    for off, value in fields.items():
        q.p(q.b + off, value, 4)
    for off, value in zip((0x240, 0x244, 0x24C), sizes, strict=True):
        q.p(q.b + off, value, 4)
    q.p(q.cli + 0x68, sum(1 << c for c in cores), 4)
    q.defaults()
    q.call(7650, q.m, q.status)
    ops = q.section()
    assert q.g(q.tcfg + 0x20, 8) == int.from_bytes(image, "little")
    post, pre = struct.unpack("<II", image)
    before = (pre * divide + ticks - 1) // ticks
    after = ((post + 64) * divide + ticks - 1) // ticks + 1
    observed = [(k, v) for op, k, v in ops if op == "W" and
                (0x20290 <= k <= 0x202A4 or k == 0x20420)]
    word = (fields[0x2CC] << 24) | (fields[0x280] * divide)
    assert observed == [
        (0x20420, 0x30000000 | word), (0x20290, before), (0x20294, 0),
        (0x20298, after), (0x2029C, 0), (0x20420, 0x08000000 | word),
        (0x202A0, records), (0x202A4, 0),
    ], observed
    assert [v for op, k, v in ops if op == "W" and k == 0x20134] == (
        [0xE801E848] if fields[0x70] else []
    )
    return (before, after), ops

def selected(ops):
    # Keep both reads and writes. The rate trace additionally programs the
    # converters, which the standalone segmented trace takes as initialized.
    return [item for item in ops if any(lo <= item[1] <= hi for lo, hi in
            ((0x20280, 0x202FF), (0x20400, 0x2043F), (0x21010, 0x21020)))]




def steady_timing(mode):
    """Ask the NI ADC driver for successive changes after one alignment."""
    from trace_interleave import alignment

    q = Board()
    q.setup_board()
    q.call(7628, q.m, q.status)
    q.bus.update({0x20E5C: 0x41C, 0x20108: 0})
    adc = q.m + 0x710
    cfg = q.alloc(0x700)
    q.copyfill(cfg, q.m + 0x8D0, 0x5B8)
    q.p(cfg + 0x6C, mode, 4)
    q.p(cfg + 0x74, 0, 4)

    def apply(on):
        q.ops.clear()
        q.p(cfg + 0x70, on, 4)
        q.call(11778, adc, cfg + 0x4F0, cfg + 0x10, 0, q.m + 0xF6C, q.status)
        return [(k, v) for op, k, v in q.ops if op == "W"]

    prefix = alignment(mode)
    assert apply(0)[:len(prefix)] == prefix
    writes = [apply(x) for x in (0, 1, 1, 0, 0)]
    assert writes == [[], [(0x20134, 0xE801E848)], [], [(0x20134, 0x6801E848)], []]
    return [[hex(v) for _, v in row] for row in writes]

def check(root):
    import gc
    from trace_segmented import controller

    dmf_ids(root)
    attributes(root)
    a = Mapped(root)
    a.connect()
    a.bind_sizes()
    a.bind_mode()
    _, sizes = Settings(root).compute(3, 1, True)
    assert sizes == (4, 2, 2)
    steady = steady_timing(4)
    assert steady_timing(0) == steady
    segmented = []
    rates = []
    digest = sha256()
    for index in range(4):
        # Use the same two-column equivalent as trace_fetch.py. The kernel
        # adds 64 samples irrespective of the representation, so the post
        # length needs an additional 64 at two samples per raw group.
        plan = layout(index)
        result, fields = a.program(1, 0, 2*plan.pre, 2*(plan.pre + plan.post) + 64)
        assert result[1:] == (1, 4, (0, 1, 2, 3))
        for number in (1, 2, 4, 8):
            for analog in (False, True):
                counts, operations = setup(result, fields, sizes, records=number, comparator=analog)
                _, ref = controller(number, analog, index)
                prior = selected(ref)
                actual = selected(operations)
                assert len(actual) == len(prior) == 14
                diff = [(x, y) for x, y in zip(prior, actual) if x != y]
                assert diff == [
                    (("W", 0x20420, 0x30000001), ("W", 0x20420, 0x32000001)),
                    (("W", 0x20420, 0x08000001), ("W", 0x20420, 0x0A000001)),
                ]
                digest.update(json.dumps(actual, separators=(",", ":")).encode("ascii"))
                assert counts == (plan.pre // 8, plan.post // 8 + 9)
            gc.collect()
        segmented.append(dict(rawPre=plan.pre, rawPost=plan.post, counts=counts,
                              twoColumnPre=2*plan.pre, twoColumnPost=2*plan.post + 64))

    # 513 and 1535 distinguish the two fields and expose premature rounding.
    perturbations = 0
    for d in sorted((*RATIOS, 750)):
        baseline = None
        for flag in (0, 1):
            result, fields = a.program(d, flag, 513, 2048)
            _, divider, mode, cores = result
            counts, actual = setup(result, fields, sizes)
            assert divider * fields[0x280] == d
            assert len(actual) == 970
            assert counts == ((513*d + 15)//16, (1599*d + 15)//16 + 1)
            if baseline is not None:
                assert selected(actual) == selected(baseline)
            baseline = actual
            # Independently suppress one field in private memory. Check the
            # entire ordered bus trace, not just the words that differ.
            for member, old in ((0x70, 0), (0x280, 1), (0x2CC, 0)):
                if fields[member] == old:
                    continue
                changed, control = setup(result, {**fields, member: old}, sizes)
                assert counts == changed
                if member == 0x70:
                    expected = [x for x in actual if x != ("W", 0x20134, 0xE801E848)]
                else:
                    old_word = (d if member == 0x2CC else 0x02000000 | divider)
                    expected = [
                        (op, addr, (value & 0xF8000000) | old_word)
                        if op == "W" and addr == 0x20420 else (op, addr, value)
                        for op, addr, value in actual
                    ]
                assert control == expected
                perturbations += 1
            rates.append(dict(request=d, averagingAttribute=flag, expertDivisor=divider,
                              mode=mode, cores=cores, timingFactor=fields[0x220],
                              multiplier=fields[0x280], counts=counts,
                              ratioWrites=[hex(v) for op,k,v in actual if op == "W" and k == 0x20420]))
            gc.collect()

    assert len(rates) == 16 and perturbations == 39
    return dict(
        actualHardware=False, niScope="26.8", physicalLaneOrderVerified=False,
        offset0x1d0="post", offset0x1d4="pre", enabledInputs=2,
        comparedPrograms=32, selectedOperationsPerProgram=14, selectedSha256=digest.hexdigest(),
        records=[1, 2, 4, 8], comparator=[False, True], segmented=segmented,
        afterAlignment=dict(modes=[0, 4], requests=[0, 1, 1, 0, 0], writesAt0x20134=steady),
        controls=perturbations, boardOperationsPerRate=970, additionalTimingWrite="0xe801e848",
        uneven=dict(pre=513, post=1535, cases=rates),
    )


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Run without -O")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("package", type=Path)
    parser.add_argument("--verify", type=Path, help="compare against a checked-in receipt")
    args = parser.parse_args()
    result = json.dumps(check(args.package), indent=2, sort_keys=True, allow_nan=False) + "\n"
    if args.verify:
        if args.verify.read_bytes() != result.encode():
            raise SystemExit("NI count receipt differs")
        print("32 segmented selections, 16 rate programs and 39 isolated field changes matched")
    else:
        print(result, end="")
