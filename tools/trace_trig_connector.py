"""Offline PXIe-5160 (2 CH) TRIG BNC cross-check on the pinned NI 26.8 libraries.

Run only local binaries from this project. The Expert graph has three
analog paths. Only CH0 and CH1 are requested as sample channels. The
NI kernel sees synthetic CH0, CH1, ADC trim, routes and register reads.
Slot 2, source, thresholds, timing and coupling use the expert's outputs.
No extension, card, network service or power supply is opened.
"""
import argparse
from itertools import product as combinations
import hashlib, json, struct, subprocess, tempfile
from pathlib import Path
from calibration_map import Key, layout, control_keys, HIGH_Z, AC, DC, LOGICAL_BYTES
from trace_adc_trim import code
from trace_analog_delay import Timing
from trace_edge_levels import fp
from trace_edge_path import Analog
from trace_frontend_binding import Bias
from trace_frontend_commit import adc_vector, input_vector, serial
from trace_input_binding import Inputs
from trace_rate_binding import Clock
from trace_trig_graph import aliases, product, unlisted, ThirdCap, LinkedRange
from trace_trigger_binding import BoundTiming
from verify_calibration import validate

ROWS = {entry.key: entry.offset for entry in layout()}
CONTROL = list(control_keys())


def positions(z, ac, rising):
    high = z == HIGH_Z
    mv = 10000 if high else 5000
    band = 300 if high else 500
    coupling = DC if high or not ac else AC
    edge = 10280 if rising else 10171

    def where(field, required):
        matches = [offset for f, offset, _, keys in CONTROL if f == field and keys == required]
        assert len(matches) == 1
        return matches[0]

    keys = [where(114, {0xB0: 3, 0x40: float(z), 0x58: mv / 1000})]
    keys += [ROWS[Key(f, 2, 0, z, coupling, band, mv)] for f in (11, 12, 13)]
    keys += [where(10, {0x38: 2, 0x68: k, 0x70: edge, 0x78: j}) for j in (10469, 10470) for k in (0, 1)]
    keys += [where(7, {0x38: 2, 0x58: 2.0 if high else 20.0}), where(1, {0x38: 2, 0x70: edge})]
    return keys


def synthetic():
    data = bytearray([0xCD]) * LOGICAL_BYTES
    struct.pack_into("<II", data, 8040, 175, 75)
    for row in combinations((50, HIGH_Z), (0, 1), (False, True)):
        z, ac, rising = row
        values = (
            5220.875 if z == HIGH_Z else 9654.125,
            31034 if z == HIGH_Z else 31904 + ac,
            11.185 if z == HIGH_Z else 6.05 + ac / 50.0,
            0.000115 if z == HIGH_Z else 0.0001 - ac * 0.00025,
            2037 + int(rising) * 37,
            1550.25 + 7 * rising,
            2016 + int(rising) * 42,
            1543.25 + 2 * rising,
            47321 if z == HIGH_Z else 32846,
            (1 if rising else -1) * 1.33e-9,
        )
        for pos, fmt, v in zip(positions(*row), "fIffIfIfIf", values):
            struct.pack_into("<" + fmt, data, pos, v)
    return bytes(data)


def grid():
    for z, ac, rise in combinations((50, HIGH_Z), (0, 1), (0, 1)):
        lim = 2500 if z == 50 else 5000
        for mv in (-lim, 1 - lim, -lim // 2, -40, -1, 0, 1, 40, lim // 2, lim - 1, lim):
            yield z, ac, rise, mv, 0
        for mv, width in ((0, 25), (0, 250), (-100, 125), (100, 125), (0, lim)):
            yield z, ac, rise, mv, width


def native(exe, data):
    with tempfile.TemporaryDirectory() as folder:
        table = Path(folder) / "coefficients.bin"
        table.write_bytes(data)
        rows = list(grid())
        payload = "".join(" ".join(map(str, r)) + "\n" for r in rows)
        result = subprocess.run(
            [str(exe.resolve()), str(table)],
            check=True,
            text=True,
            capture_output=True,
            input=payload,
            timeout=20,
        )
    lines = result.stdout.splitlines()
    assert len(lines) == len(rows) == 128
    for r, line in zip(rows, lines):
        fields = line.split()
        assert len(fields) == 28
        yield r, list(map(int, fields[:21])), list(map(float, fields[21:]))


def kernel(directory, measured, record, trigger, term, numbers, rising, ac, z):
    """Independently reconstruct serial writes and waits for one cold configuration."""
    sim = Analog(directory)
    q = sim.q
    q.p(q.cli + 4, 10, 4)
    for ch in (0, 1):
        input_vector(q, ch, measured)
    assert len(record) == 36 and len(trigger) == 36 and len(term) == 4
    q.u.mem_write(q.cfg + 2 * 0x74, record)
    adc_vector(q, None)
    q.u.mem_write(q.b + 0x3A8, struct.pack("<21I", *sim.trigger))
    q.u.mem_write(q.b + 0x3A8, trigger)
    q.u.mem_write(q.b + 0x3EC, term)
    q.defaults()
    ops = serial(q.section())
    assert q.g(q.status + 8, 4) == 0
    bias, cap, low, high = numbers[10:14]
    latch, wire = numbers[-2:]
    assert latch == 2 * (1 - ac) + (z == 50)
    assert wire == (0x4021FD6DD if z == 50 else 0x4031F56DE)
    cmd = 0x2520701
    want = [(0x2024C, 16)] + [(cmd, 0xA0), ("us", 10000)] * 3 + [(cmd, 0xA0), ("us", 500)]
    for i in (0, 1):
        base = 0x180000 + (i << 16)
        want.extend(
            [
                (0x65A1701, base | 0x8107 + i),
                (0x60E1701, base | 0x7710 + i * 8),
                (0xF422410 + (i << 18), 0x4031F56DC),
                (0x25E0701, 2 if not i else 10),
                ("us", 40650),
            ]
        )
    w = 0xF4A2410
    packed = (latch << 4) | 10
    want.extend(
        [
            (0x65A1701, 0x1A0000 | bias),
            (0x60E1701, 0x1A0000 | cap),
            (w, wire | (1 << 24) if z == 50 else wire),
            (0x25E0701, packed),
            ("us", 42650 if z == 50 else 40650),
        ]
    )
    if z == 50:
        want.extend([(w, wire), (0x25E0701, packed), ("us", 1000)])
    for adc in range(4):
        want.extend(
            (0x2021710, v)
            for v in [
                0x8F0001 + adc,
                0x930007,
                0xA20000 + code(91, adc),
                0xA00000 + code(90, adc),
                0xA40000 + code(92, adc),
                0x9000A8,
            ]
        )
        want.extend([(0x2020F10, 17), (0x2031710, None)] * 2)
        want.append((0x2021710, 0x900000))
    want.extend(
        [
            ("us", 500),
            (cmd, 0xA4),
            (0xF422410, 0x5031F56DC),
            (0xF462410, 0x5031F56DC),
            (w, wire | (2 << 32)),
        ]
    )
    if rising:
        want.append((0x20E0C, 0x20002C))
    want.extend(
        [(0x6561701, 0x180000 + (high << 4)), (0x6561701, 0x190000 + (low << 4)), ("us", 500), ("us", 500)]
    )
    assert len(ops) == len(want)
    for i, (got, expected) in enumerate(zip(ops, want)):
        assert got == expected, (i, got, expected)
    return len(want)


class Check:
    def __init__(self, directory):
        self.directory = directory
        self.blob = (directory / "files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0").read_bytes()
        q = self.route = LinkedRange(self.blob)
        self.count = product(q, self.blob)
        assert self.count == 3
        q.connect()
        self.ranges = ThirdCap(self.blob)
        self.bias = Bias(self.blob)
        self.bias.connect(self.count)
        self.bias.select(2)
        self.timing = Timing(self.blob)
        self.tdc = BoundTiming(self.blob)
        self.tdc.connect()
        self.inputs = Inputs(self.blob, self.count)
        rows = json.loads((Path(__file__).resolve().parents[1] / "tests/tomic-frontend.json").read_bytes())[
            "rows"
        ]
        self.measured = next(r for r in rows if r[0] == HIGH_Z and r[1] == 1 and r[3:5] == [0, 0])
        self.clocks = self.channels()

    def channels(self):
        clock = Clock(self.directory, self.count)
        result = []
        for d in (1, 500, 12500):
            divider, rows, w = clock.issue(d, 3)
            assert not w[0x402] and 0x302 not in w
            assert (w[0x400], w[0x401]) == (((0, 1), (2, 3)) if d == 1 else ((0,), (2,)))
            assert w[0x6E8] == (4 if d == 1 else 0)
            result.append(dict(divisor=d, bank=w[0x6E8], cores=[list(w[0x400]), list(w[0x401])]))
        return result

    def compare(self, exe, data):
        count = steps = commits = 0
        profiles = []

        def read(key, fmt="f"):
            return struct.unpack_from("<" + fmt, data, key)[0]

        tdc = self.tdc.field(0x2773, read(8044, "I"), read(8040, "I"))
        for (z, ac, rise, mv, width), nums, model in native(exe, data):
            keys = positions(z, ac, rise)
            assert nums[:10] == keys
            gain, mid, scale, zero, lo, los, hi, his, cap, delay = keys
            levels = {10469: (read(lo, "I"), read(los)), 10470: (read(hi, "I"), read(his))}
            band = 500 if z == 50 else 300
            span, actual = self.ranges.profile(z, ac, 4, read(scale), read(cap, "I"))
            bias = self.bias.evaluate(
                2,
                span,
                0.0,
                float(z),
                band * 1e6,
                AC if ac else DC,
                {114: read(gain), 11: read(mid, "I"), 13: read(zero)},
            )
            off = fp(self.bias.writes[0x198])
            center = 0.0 if ac else off
            q = self.route
            lower, upper = q.compute(
                z, ac, rise, span, actual, 0.0, off, mv / 1000.0, levels, width / 1000.0
            )
            assert nums[10:17] == [
                bias,
                read(cap, "I"),
                lower,
                upper,
                read(8044, "I"),
                read(8040, "I"),
                int(span * 1000),
            ]
            resolved = [
                center - (actual / slope) * (middle - n)
                for (middle, slope), n in zip(levels.values(), (lower, upper))
            ]
            # ARM may contract the final inverse conversion to an FMA.
            # The digital programming words and stored floats above are exact.
            wanted = [actual, off, read(gain), center, *resolved, read(delay)]
            assert model[0] == actual and model[2] == read(gain) and model[-1] == read(delay)
            assert all(abs(a - b) <= 2e-15 for a, b in zip(model, wanted)), (model, wanted)
            count += 1
            if mv != 40 or width:
                continue
            # One complete virtual commit per impedance, coupling and edge.
            # A disabled sample path is still present for the TRIG comparator.
            for source in (0, 1, 2):
                fields = self.inputs.evaluate(2, z, ac, 0, 0, source)
                assert struct.unpack("<4I", fields) == (ac, z, nums[18], int(source == 2))
            self.timing.full(2, 10280 if rise else 10171, read(delay), 0x2773, 2.5e9, 1, 0)
            record = bytearray(36)
            record[16:32] = fields
            for builder, offset in ((self.ranges, 0), (self.ranges, 8), (self.bias, 32)):
                record[offset : offset + 4] = builder.u.mem_read(builder.inputs + 2 * 0x74 + offset, 4)
            assert struct.unpack("<9I", record) == (nums[17], 0, nums[11], 0, ac, z, nums[18], 1, bias)
            q.u.mem_write(q.settings + 0x3C0, tdc)
            trigger = bytes(q.u.mem_read(q.settings + 0x3A8, 36))
            term = bytes(q.u.mem_read(q.settings + 0x3EC, 4))
            steps += kernel(self.directory, self.measured, bytes(record), trigger, term, nums, rise, ac, z)
            commits += 1
            profiles.append(
                dict(
                    ohm=z,
                    coupling="AC" if ac else "DC",
                    rising=bool(rise),
                    levelMV=mv,
                    lowDAC=lower,
                    highDAC=upper,
                    bias=bias,
                    compensation=nums[11],
                    calibratedSpanV=actual,
                    offsetV=off,
                    centerV=center,
                    tableDelayNS=read(delay) * 1e9,
                )
            )
        assert count == 128 and commits == 8 and steps == 632
        return dict(
            comparisons=count,
            virtualConfigurations=commits,
            serialAndWaits=steps,
            sampleAt40mV=profiles,
            sha256=hashlib.sha256(data).hexdigest(),
        )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("calculator", type=Path)
    parser.add_argument("--table", action="append", default=[], type=Path)
    args = parser.parse_args()
    check = Check(args.directory)
    report = dict(
        offline=True,
        hardwareAccess=False,
        externalSignalVerified=False,
        product="PXIe-5160 (2 CH)",
        niScope="26.8.0",
        analogPaths=check.count,
        triggerSlot=2,
        unlistedControlSource=unlisted(check.blob),
        acquisition=check.clocks,
        lookup=aliases(args.directory, check.blob),
        runs={},
    )
    report["runs"]["synthetic"] = check.compare(args.calculator, synthetic())
    for table in args.table:
        assert table.is_file() and table.stat().st_size <= 1024 * 1024
        value = json.loads(table.read_bytes())
        card, version = value["card"], value["version"]
        assert card in ("A", "B") and type(version) is int and 90 <= version
        key = f"v{version}-{card}"
        assert key not in report["runs"]
        data = validate(value, card, value["registryID"], version)
        report["runs"][key] = check.compare(args.calculator, data)
    print(json.dumps(report, indent=2, sort_keys=True, allow_nan=False))


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("run with assertions enabled")
    main()
