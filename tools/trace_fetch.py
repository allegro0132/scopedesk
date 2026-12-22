"""Exercise the NI-SCOPE normal acquisition reader in isolated x86-64 memory.
Run the 26.8 user and kernel functions with synthetic dependency values.
An optional v102 archive adds a recorded ADC step test. No live sessions.
"""
import json
import struct
import sys
from hashlib import sha256
from itertools import permutations
from pathlib import Path

from trace_calibration import Runtime, STACK, regid, rsp
from trace_edge_levels import bits
from trace_vertical_scale import Scaling


class Normal(Runtime):
    def __init__(self, directory):
        super().__init__((directory / "files/usr/lib/x86_64-linux-gnu/libnihsdru.so.26.8.0").read_bytes())
        assert self.get(0x1DCFD8 + 40) == 0xAF310
        self.conversions = []
        self.hook(0xAC1C0, self.converter)
        self.hook(0xAC980, self.converter)
        self.settings = self.allocate(0x470)
        self.slots = self.allocate(0x100)
        self.out = self.allocate(0x60)
        self.meta = self.allocate(0x100)
        self.outputs = [self.allocate(65536) for i in range(2)]
        self.scaling = self.allocate(256)
        self.source = self.allocate(65536)
        for x, y in [(0x264, 1), (0x268, 10), (0x2B0, 2), (0x2C0, 2)]:
            self.put(self.settings + x, y, 4)
        self.put(self.settings + 0x2E8, self.scaling)
        self.put(self.slots, self.out)
        for i in range(2):
            self.put(self.scaling + i * 0x58 + 0x30, bits(0.0))
            self.put(self.scaling + i * 0x58 + 0x38, bits(1.0))

    def converter(self, u, addr, *_):
        self.conversions.append((addr, self.arg(0), self.arg(1)))

    def convert(self, lanes, payload, left=True, order=None):
        assert lanes in (1, 2) and len(payload) % lanes == 0
        if order is None:
            order = list(range(lanes))
        m = len(payload) // lanes
        assert 1 <= m <= 8192
        self.put(self.settings + 0x248, int(left), 4)
        self.put(self.settings + 0x2C8, lanes, 4)
        self.put(self.slots + 48, len(order), 4)
        self.put(self.slots + 8, self.out + len(order) * 24)
        self.put(self.slots + 16, self.out + len(order) * 24)
        binary = struct.pack("<%dh" % len(payload), *payload)
        self.u.mem_write(self.source, binary)
        for j, i in enumerate(order):
            assert 0 <= i < lanes
            self.put(self.out + 24 * j, i | (i << 32))
            self.put(self.out + 24 * j + 8, self.meta + j * 64)
            self.put(self.meta + j * 64 + 24, 0, 4)
            self.put(self.out + 24 * j + 16, self.outputs[j] + 32)
            self.u.mem_write(self.outputs[j], b"\xa5" * (m * 2 + 64))
        self.conversions = []
        self.call(0xAF310, self.obj, self.slots, self.settings, m, self.source, self.status)
        assert self.conversions == [(0xAC980 if left else 0xAC1C0, lanes, i) for i in order]
        assert self.u.mem_read(self.source, len(binary)) == binary
        result = []
        for j in range(len(order)):
            a = self.outputs[j]
            assert (
                self.get(self.out + 24 * j + 16) == a + 32 + 2 * m
                and self.get(self.meta + j * 64 + 24, 4) == m
            )
            assert self.u.mem_read(a, 32) == self.u.mem_read(a + 32 + 2 * m, 32) == b"\xa5" * 32
            result.append(struct.unpack("<%dh" % m, self.u.mem_read(a + 32, 2 * m)))
        return result


class Settings(Scaling):
    symbols = {**Scaling.symbols, "aSERKNS0_5tTypeE": 0x1760A0, "aSERKS0_": 0x175DE0, "C1Ev": 0x176060}

    def __init__(self, directory, inputs=2):
        super().__init__(directory)
        for pc, decl in [(0x7CC00, 0x176080), (0x7BD90, 0x175DB0)]:
            self.reloc[pc] = decl
            self.hook(self.runtime + pc, self.link)
        self.clients = {}
        self.k = self.allocate(0x600)
        self.uconf = self.allocate(0x600)
        self.device = self.allocate(0x1B000)
        self.analog = [self.allocate(0x6000) for _ in range(inputs)]
        ptr = self.allocate(inputs * 8)
        for i, p in enumerate(self.analog):
            self.put(ptr + 8 * i, p)
        self.put(self.device + 0x30, ptr)
        self.put(self.params + 0x300, inputs, 4)
        self.hook(0x2461D0, self.base)
        self.saved = {}
        self.values = {}
        self.normal = self.client(0x490048, 0x268840)
        self.alignment = self.client(0x48F4B8, 0x25B9A0)
        self.input_type = self.client(0x48F1E8, 0x25E0C0)
        self.components = self.client(0x491E80, 0x25CB10)
        self.channel_nodes = [self.node(p + 0x12C8) for p in self.analog]
        self.nodes = {
            x: self.node(self.device + x)
            for x in (
                0x199C8,
                0xDB70,
                0x18FA0 + 0xB8,
                0xD770,
                0xD670,
                0xD570,
                0x16178,
                0x16320,
                0x164C8,
                0x680,
                0xD370,
                0xDA70,
                0x16240,
                0x17AD8,
                0x17F08,
            )
        }
        for i in range(3):
            self.put(self.components + 0x128 + 8 * i, self.node(self.allocate(64)))
        self.put(self.components + 0x140, self.node(self.allocate(64)))
        # Supply capacity for the channel references. NI writes the entries.
        p = self.allocate(inputs * 8)
        for j, x in enumerate((p, p + inputs * 8, 0, p + inputs * 8)):
            self.put(self.normal + 0x120 + 8 * j, x)
        s = self.uconf
        # Actual operand setup for grouped kernel and user settings. Resume
        # after unrelated controller registrations. No PCI accessors exist.
        self.piece(
            0x222ECC,
            0x222F19,
            rbx=self.k,
            rbp=self.normal - 0x56B8,
            r12=self.status,
            r13=self.obj,
            r14=self.device,
            r15=s,
        )
        self.piece(
            0x349D91,
            0x349DBD,
            rbx=s,
            rbp=self.device,
            r12=self.alignment - 0x7508,
            r13=self.status,
            r14=self.obj,
        )
        self.piece(
            0x356C5B,
            0x356C7F,
            rbp=self.obj,
            r12=self.input_type - 0x8B38,
            r13=self.device,
            r14=self.status,
            r15=s,
        )
        self.piece(
            0x349DBD, 0x349DEA, rbx=s, rbp=self.device, r13=self.status, r14=self.obj, r15=self.components
        )
        assert [self.get(self.normal + o) for o in (0xE0, 0xE8, 0xF0, 0xF8, 0x100)] == [
            s + 0x2C8,
            s + 0xD0,
            self.k + 0x24C,
            self.k + 0x240,
            self.k + 0x244,
        ]
        assert self.get(self.alignment + 0xF8) == s + 0x248
        assert all(self.get(p + i * 8) == v for i, v in enumerate(self.channel_nodes))
        assert (
            self.get(self.input_type + 0x100) == s + 0x2A8 and self.get(self.input_type + 0x108) == s + 0x268
        )
        assert self.get(self.normal + 0xE0) == s + 0x2C8 and self.get(self.components + 0x118) == s + 0x264

    def piece(self, start, end, **regs):
        self.u.reg_write(rsp, STACK - 128)
        for r, v in regs.items():
            self.u.reg_write(regid(r), v)
        self.run(start, end, 50000)

    def base(self, u, addr, *_):
        assert self.arg(0) in self.clients and self.arg(2) == self.status
        self.ret()

    def client(self, table, calc):
        p = self.allocate(0x200)
        assert self.get(table + 0x58) == calc, (hex(table), hex(self.get(table + 0x58)))
        self.put(p, table)
        self.put(p + 0xD0, 1, 4)
        self.put(p + 0xD8, self.params)
        self.clients[p] = calc
        return p

    def node(self, p):
        self.put(p, self.access)
        self.values[p] = 0
        return p

    def proxy(self, u, addr, *_):
        key = self.arg(0)
        off = addr - 0x600000
        if key not in self.values:
            raise AssertionError(("node", hex(key), hex(off)))
        if off in (0x10, 0x18):
            assert self.arg(1) in self.clients
            return self.ret(key)
        if off in (0x20, 0x28) and self.arg(1) == self.status:
            self.put(key + 8, self.values[key])
            return self.ret(key + 8)
        if off == 0x20 and self.arg(2) == self.status:
            self.saved[key] = self.get(self.arg(1), 4)
            return self.ret()
        raise AssertionError(("method", hex(key), hex(off)))

    def compute(self, mask, mix, aligned, size=2, bits_count=10):
        assert size in (1, 2, 4) and 0 <= mask < 4 and mix in (0, 1)
        for i, p in enumerate(self.channel_nodes):
            self.values[p] = (mask >> i) & 1
        for k, v in (
            (0xDB70, mix),
            (0xD770, 0x27E1 if aligned else 0),
            (0x16178, size),
            (0x680, bits_count),
            (0x17F08, 0),
            (0xD370, 1024),
        ):
            self.values[self.nodes[k]] = v
        self.saved = {}
        for actor in self.clients:
            self.call(self.clients[actor], actor, self.status)
        values = tuple(self.get(self.uconf + x, 4) for x in (0x248, 0x264, 0x268, 0x2B0, 0x2C8, 0xD0))
        kernel = tuple(self.get(self.k + x, 4) for x in (0x240, 0x244, 0x24C))
        return values, kernel


def compare_settings(directory, reader):
    m = Settings(directory)
    count = samples = 0
    for mix in (0, 1):
        for mask in range(4):
            num = max(1, mask.bit_count()) if mix else 1
            kernel = (4, 2, num) if mix else (1, 1, 1)
            for aligned in (False, True):
                for size in (1, 2, 4):
                    user, k = m.compute(mask, mix, aligned, size)
                    assert user == (aligned, 1, min(10, 8 * size), size, num, num) and k == kernel, (user, k)
                    count += 1
                    if not mask or size != 2:
                        continue
                    # Distinct ramps for each stream, both signed rails included.
                    for n in (1, 17, 1024, 4096):
                        payload = [
                            ((((j + (i + 1) * 327) & 1023) - 512) << (6 if aligned else 0))
                            for j in range(n)
                            for i in range(num)
                        ]
                        for order in ([0],) if num == 1 else ([0], [1], [0, 1], [1, 0]):
                            got = reader.convert(num, payload, aligned, order)
                            assert got == [tuple(payload[i::num]) for i in order]
                            samples += n * len(order)
    u, actual = m.compute(3, 1, True)
    return dict(settings=count, syntheticWords=samples, twoInputUser=u, twoInputKernel=actual)


def compare_recordings(path, reader):
    # Revalidate each saved page, receipt, digest and the session's file hash
    # before presenting any data to the pinned NI user-mode reader.
    from verify_full_analog import verify

    session = json.loads((Path(__file__).resolve().parents[1] / "docs/v102-session.json").read_bytes())
    assert session["probeVersion"] == 102 and not session["externalConnection"]
    layouts = set(permutations(range(4)))
    records = []
    for suffix in ("", "-2", "-3", "-4"):
        for name in "AB":
            filename = path / ("v102-fast" + suffix) / (name + ".pxfast")
            summary = session["analog"]["full-" + name.lower() + suffix]
            contents = []
            with filename.open("rb") as f:
                digest = sha256(f.read()).hexdigest()
                assert digest == summary["scopeDesk"]["fileSHA256"]
                f.seek(0)
                info = verify(f, retain=contents)
            assert info == {k: v for k, v in summary.items() if k != "scopeDesk"}
            assert info["version"] == 102 and len(contents) == 2 and name == info["card"]
            source = info["triggerInput"]
            sign = 1 if info["rising"] else -1
            for index, data in enumerate(contents):
                # Compare the exact 4096 groups used by the recording verifier.
                steps = info["deltas"][index]
                allowed = set()
                for permutation in layouts:
                    w = [steps[j] for j in permutation]
                    # Both temporal positions of the driven source must move.
                    if all(
                        64 * 4096 <= sign * w[i] <= 576 * 4096 if i % 2 == source else abs(w[i]) <= 12 * 4096
                        for i in range(4)
                    ):
                        allowed.add(permutation)
                layouts.intersection_update(allowed)
                words = memoryview(data).cast("h")

                def decode(start, reorder):
                    raw = words[start * 4 : (start + 4096) * 4]
                    if reorder:
                        raw = [raw[j + t] for j in range(0, len(raw), 4) for t in (0, 2, 1, 3)]
                    slots = reader.convert(2, raw)
                    assert all(v % 64 == 0 for stream in slots for v in stream)
                    return [sum(stream) // 64 for stream in slots]

                def delta(reorder):
                    a = decode(0, reorder)
                    b = decode(len(words) // 4 - 4096, reorder)
                    return [b[i] - a[i] for i in range(2)]

                direct = delta(False)
                swapped = delta(True)
                assert direct == [steps[0] + steps[2], steps[1] + steps[3]]
                assert swapped == [steps[0] + steps[1], steps[2] + steps[3]]
                assert sign * swapped[source] >= 64 * 8192 and abs(swapped[1 - source]) <= 12 * 8192
                assert abs(direct[1 - source]) > 12 * 8192
                # Compare the two possible directions separately using a
                # fixed sample of quiet regions at both ends of each record.
                scores = []
                for lane in (0, 2):
                    pos = neg = 0
                    sums = [0, 0]
                    for base in [
                        *range(0, 64 * 8192, 8192),
                        *range(len(words) // 4 - 64 * 8192, len(words) // 4, 8192),
                    ]:
                        a = words[base * 4 + lane : (base + 8192) * 4 + lane : 4]
                        b = words[base * 4 + lane + 1 : (base + 8192) * 4 + lane + 1 : 4]
                        # Equal center support makes endpoint offsets cancel.
                        x = a[1:-1]
                        y = b[:-2]
                        z = b[2:]
                        assert len(x) == len(y) == len(z) == 8190
                        u = sum(x)
                        lo = len(x) * sum(map(int.__mul__, x, y)) - u * sum(y)
                        hi = len(x) * sum(map(int.__mul__, x, z)) - u * sum(z)
                        pos += int(lo > hi)
                        neg += int(hi > lo)
                        sums[0] += lo
                        sums[1] += hi
                    scores.append(
                        dict(
                            before=pos,
                            after=neg,
                            covarianceDifference=(sums[0] - sums[1]) / (128 * 8190**2 * 64**2),
                        )
                    )
                records.append(
                    dict(
                        card=name,
                        round=info["round"]["number"],
                        slot=index + 1,
                        input=source,
                        rising=info["rising"],
                        dataSHA256=info["dataSHA256"][index],
                        directDelta=[d / 8192 for d in direct],
                        pairDelta=[d / 8192 for d in swapped],
                        lagComparison=scores,
                    )
                )
    assert len(records) == 16 and len(layouts) == 4 and (0, 2, 1, 3) in layouts
    return dict(
        session=102,
        possibleOrders=sorted(layouts),
        records=records,
        directionVerified=False,
        physicalChannelsVerified=False,
        timebaseVerified=False,
    )


def check_kernel(fields, exhaustive):
    # Re-express the measured four-word windows in units of two int16s.
    # 16 sample periods per nominal tick and +64 points at the far end are
    # explicit geometry inputs. NI's fixed tail padding works in points.
    from trace_segmented import MEMORY, controller, layout, source, decode_record, Board, k
    from trace_windows import timing, allocation
    from trace_capture import fetch

    assert fields == (4, 2, 2)
    ops_count = cases = transfers = odd = slots = 0
    audit = sha256()
    for index in range(4):
        mode = layout(index)
        for count in (1, 2, 4, 8):
            span = MEMORY // count
            words, rows = source(count, True, index)
            for lo, hi in ((73, 171), (75, 178)):
                raw, baseline = controller(count, True, index)
                width = hi - lo
                q = Board()
                q.initialize()
                q.slot_bytes = span
                for off, value in zip((0x240, 0x244, 0x24C), fields):
                    q.p(q.b + off, value, 4)
                for off, value in (
                    (0, 1),
                    (4, 1),
                    (8, hi),
                    (12, lo),
                    (0x20, 2 * mode.post + 64),
                    (0x24, 2 * mode.pre),
                    (0x70, 16),
                ):
                    q.p(q.tcfg + off, value, 4)
                q.p(q.tcfg + 0x18, count)
                q.p(q.tcfg + 0x110, 4112)
                q.p(q.b + 0x3C0, 0, 4)
                q.p(q.b + 0xC0 + 3 * 20 + 8, 1, 4)
                q.p(q.b + 0xC0 + 3 * 20 + 12, 1, 4)
                q.defaults()
                q.call(7650, q.m, q.status)
                actual = q.section()
                assert actual == baseline and len(actual) == 319
                ops_count += len(actual)
                t = q.g(q.t + 0x260)
                dest = q.alloc(count * 48)
                q.hook(8844, lambda: 0)
                q.p(t + 0x80, dest)
                q.p(t + 0x88, dest + count * 48)
                q.p(t + 0xF0, 1, 1)
                q.p(t + 0x108, 0, 4)
                for i, row in enumerate(rows):
                    decoded = decode_record(words, tdc=True, index=i, stride=2, capacity=count)
                    assert decoded["ready"] and decoded["slots"] == row[:-1] + [row[-1] * 2]
                    for j, value in enumerate(decoded["slots"]):
                        q.p(dest + i * 48 + j * 8, value)
                for j, value in enumerate(decoded["counters"]):
                    q.p(t + 0xA0 + 8 * j, value)
                q.handlers.pop(q.syms[k(8849)])
                q.hook(1210, lambda: q.p(q.arg(1), 10, 4))
                for points, block in ((2048, 16640), (3840, 30976)):
                    assert (
                        allocation(q, points * 2, 2)[1]
                        == allocation(raw, points, 4)[1]
                        == ("supplied", block)
                    )
                helper = q.alloc(16)
                out = [q.alloc(8) for _ in range(6)]
                for i, (_, ref, fine, start, _, stop) in enumerate(rows):
                    vals = timing(q, i, 3)
                    a = vals[3] // 2
                    assert vals[0] == 1 and vals[1] - vals[3] == 2 * (mode.pre + mode.post) + 64
                    assert vals[1] <= 2 * stop and vals[3] >= 0
                    slots += 1
                    # NI k717 must produce identical descriptors, seeks,
                    # credit, cleanup and stream requests for a given byte
                    # window in both representations, including the wrap.
                    for offset, points, block in (
                        (a, 2048, 16640),
                        (a + mode.pre - 1024, 2048, 16640),
                        (a + mode.pre, 3840, 30976),
                        (a + mode.pre + mode.post - 3840, 3840, 30976),
                    ):
                        if (offset * 8) % span + block > span:
                            # The driver uses a separate split reader here.
                            offset = offset // (span // 8) * (span // 8) + span // 8 - (block // 8)

                        def commands(device, factor):
                            window = (device, offset * factor, (offset + points) * factor)
                            return fetch(
                                block,
                                points=points * factor,
                                records=count,
                                index=i,
                                slot_bytes=span,
                                window=window,
                                columns=4 // factor,
                            )["ops"]

                        left = commands(raw, 1)
                        right = commands(q, 2)
                        assert left == right
                        transfers += 1
                    if count != 2 or index != 0:
                        continue
                    target = dest + i * 48 + 16
                    for phase in range(16):
                        for code in (
                            range(256) if exhaustive else (0, lo - 1, lo, lo + 1, hi - 1, hi, hi + 1, 255)
                        ):
                            q.p(target, (fine & ~4095) | (phase << 8) | code)
                            q.call(1212, q.t, i, 3, helper, 0, *out, q.status)
                            read = tuple(q.g(x) for x in out)
                            numerator = (16 * ref + phase) * width - (min(hi, max(lo, code)) - lo)
                            point, rem = divmod(numerator - 16 * start * width, width)
                            first = point - 2 * mode.pre
                            end = first + 2 * (mode.pre + mode.post) + 64
                            origin = (16 * start + first) * width
                            assert read == (1, end, numerator, first, origin, code)
                            group, sub = divmod(numerator - 16 * start * width, 2 * width)
                            assert first // 2 + mode.pre == group and (first % 2, rem) == divmod(sub, width)
                            odd += first % 2
                            cases += 1
                            audit.update(struct.pack("<6Q", *read))
                    q.p(target, fine)
    return dict(
        layouts=32,
        setupOperations=ops_count,
        slots=slots,
        byteWindows=transfers,
        timingCases=cases,
        oddReferencePoints=odd,
        timingSHA256=audit.hexdigest(),
    )


if __name__ == "__main__":
    if not __debug__ or not 2 <= len(sys.argv) <= 4 or len(sys.argv) == 4 and sys.argv[3] != "--all":
        sys.exit("usage: python tools/trace_fetch.py NI_LINUX_DIRECTORY [VERIFIED_V102 [--all]]")
    if sys.byteorder != "little":
        sys.exit("little-endian ADC input required")
    root = Path(sys.argv[1])
    engine = Normal(root)
    expert = compare_settings(root, engine)
    result = dict(
        ni="26.8",
        deviceAccess=False,
        dependenciesSimulated=True,
        expert=expert,
        kernel=check_kernel(expert["twoInputKernel"], len(sys.argv) == 4),
    )
    if len(sys.argv) >= 3:
        result["archive"] = compare_recordings(Path(sys.argv[2]), engine)
    print(json.dumps(result, indent=2, sort_keys=True))
