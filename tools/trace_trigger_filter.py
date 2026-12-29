"""Offline NI-SCOPE 26.8 comparison for the 2-channel 5160 trigger filters.

The graph runs entirely inside Unicorn. NI code selects the source, programs
the analog input, builds the range and edge thresholds, then sees simulated
registers. A kernel commit is used only to check trigger-related writes,
never to infer a measured corner frequency or authorize a live operation.
"""
import argparse
from hashlib import sha256
from itertools import product
import json
from pathlib import Path
import struct
import subprocess
import tempfile

from calibration_map import AC, DC, HIGH_Z, Key
from trace_edge_levels import bits, fp
from trace_frontend_binding import Bias
from trace_frontend_commit import serial
from trace_input_binding import Inputs
from trace_trig_connector import CONTROL, ROWS, positions, synthetic
from trace_trig_graph import LinkedRange
from trace_trigger_binding import BoundTiming, kernel
from verify_calibration import validate
from inspect_niscope import inspect_packages


def grid():
    # The input relay and trigger selector are distinct for CH0/1.
    for src in (0, 1, 2):
        setups = (
            [(z, ac, 0, 5000 if z == 50 else 10000, 0.0)
             for z, ac in product((50, HIGH_Z), (0, 1))]
            if src == 2 else [
                (HIGH_Z, 0, 20, 1000, 0.047),
                (50, 1, 0, 2000, 0.0),
                (HIGH_Z, 1, 175, 10000, 0.0),
                (50, 0, 20, 1000, -0.031),
            ]
        )
        for setup, rising, shape in product(setups, (0, 1), (0, 1, 2)):
            if src == 2 and setup[1] and shape == 2:
                continue
            for level, width in ((0.04, 0.0), (-0.035, 0.021)):
                yield (src, *setup, rising, shape, level, width)


def keys(src, z, ac, filt, mv, rising):
    if src == 2:
        return positions(z, ac, rising)[:8]

    def control(field, attrs):
        offsets = [p for f, p, _, k in CONTROL if f == field and k == attrs]
        assert len(offsets) == 1
        return offsets[0]

    relay = AC if ac and z == 50 else DC
    band = filt or (300 if z == HIGH_Z else 500)
    result = [control(114, {0xB0: 2 * src, 0x40: float(z), 0x58: mv / 1000})]
    result += [ROWS[Key(f, src, 4, z, relay, band, mv)] for f in (11, 12, 13)]
    edge = 10280 if rising else 10171
    result += [control(10, {0x38: src, 0x68: k, 0x70: edge, 0x78: t})
               for t in (10469, 10470) for k in (0, 1)]
    return result


def virtual_table():
    data = bytearray(synthetic())
    for src, z, ac, filt, mv, _, rise, *_ in grid():
        if src == 2:
            continue
        values = [
            6127.125 + 277 * src, 30000 + 2130 * src + 97 * ac,
            mv / 1000 * (1.013 - 0.026 * src), 0.000041 * (1 + src),
            1999 + 137 * src - 15 * rise, 1421.375 + 250 * src + 14 * rise,
            2025 - 131 * src + 5 * rise, 1533.625 - 215 * src - 12 * rise,
        ]
        for pos, fmt, value in zip(keys(src, z, ac, filt, mv, rise), "fIffIfIf", values):
            struct.pack_into("<" + fmt, data, pos, value)
    return bytes(data)


def calculate(exe, data):
    vectors = list(grid())
    with tempfile.TemporaryDirectory() as folder:
        table = Path(folder) / "table.bin"
        table.write_bytes(data)
        result = subprocess.run([exe.resolve(), table], check=True, text=True,
                                input="".join(" ".join(map(str, v)) + "\n" for v in vectors),
                                stdout=subprocess.PIPE, timeout=30)
    rows = result.stdout.splitlines()
    assert len(rows) == len(vectors) == 136
    for params, line in zip(vectors, rows):
        parts = line.split()
        assert len(parts) == 26
        yield params, list(map(int, parts[:20])), list(map(float, parts[20:]))


class Check:
    def __init__(self, directory):
        self.directory = directory
        blob = inspect_packages(directory)["engine"]
        self.graph = LinkedRange(blob)
        self.graph.connect()
        self.inputs = Inputs(blob, 3)
        self.bias = Bias(blob)
        self.bias.connect(3)
        self.tdc = BoundTiming(blob)
        self.tdc.connect()
        inputs = Path(__file__).resolve().parents[1] / "tests/tomic-frontend.json"
        rows = json.loads(inputs.read_bytes())["rows"]
        self.fixed = next(r for r in rows if r[0] == HIGH_Z and r[1] == 1 and r[3:5] == [0, 0])

    def check_kernel(self, timing, words):
        src, _, mask, _, _, mux, _, polarity, _, _, lo, hi = words[:12]
        q = self.graph
        # Isolate the trigger mux and polarity from input relays. The two
        # sampled channels here use the same fixed acquisition image.
        q.u.mem_write(q.settings + 0x3C0, timing)
        levels = bytes(q.u.mem_read(q.settings + 0x3A8, 12))
        settings = bytes(q.u.mem_read(q.settings + 0x3B4, 24))
        term = bytes(q.u.mem_read(q.settings + 0x3EC, 4))
        ops = serial(kernel(self.directory, self.fixed, levels, settings, term))
        last = max(i for i, op in enumerate(ops) if op[0] == 0x2021710)
        tail = [("us", 500), (0x2520701, 0xA0 | mask)]
        for i, word in enumerate((0x031F56DC, 0x031F56DC, 0x111FD6DD)):
            selection = mux if i == src else 1
            tail.append((0xF422410 + (i << 18), ((4 | selection) << 32) | word))
        if polarity:
            tail.append((0x20E0C, 0x20002C))
        tail.extend([(0x6561701, 0x180000 + (hi << 4)),
                     (0x6561701, 0x190000 + (lo << 4)), ("us", 500)])
        # In this fixed virtual start state the first channel's HF path
        # has one fewer delay. This is not a relay timing guarantee.
        if (src, mux) != (0, 1):
            tail.append(("us", 500))
        assert ops[last + 1:] == tail, (ops[last + 1:], tail)
        return len(tail)

    def compare(self, exe, data):
        def read(pos, fmt="f"):
            return struct.unpack_from("<" + fmt, data, pos)[0]

        tdc = self.tdc.field(0x2773, read(8044, "I"), read(8040, "I"))
        n = 0
        prior = None
        kernels = {}
        digest = sha256()
        # Avoid hiding a wrong source behind identical default channel values.
        q = self.graph
        for row, words, model in calculate(exe, data):
            src, z, ac, filt, mv, off, rise, shape, level, width = row
            plan = keys(src, z, ac, filt, mv, rise)
            assert words[12:] == plan, (row, plan, words)
            gain, mid, scale, zero, lo, los, hi, his = plan
            levels = {10469: (read(lo, "I"), read(los)), 10470: (read(hi, "I"), read(his))}
            if prior != src:
                self.bias.select(src)
                prior = src
            nominal = mv / 1000
            actual = read(scale)
            band = filt or (500 if z == 50 else 300)
            code = self.bias.evaluate(
                src, nominal, off, float(z), band * 1e6, AC if ac else DC,
                {114: read(gain), 11: read(mid, "I"), 13: read(zero)}
            )
            offset = fp(self.bias.writes[0x198])
            for i in range(3):
                values = (nominal, actual, off, offset, 0, 1.0) if i == src else (
                    1.0 + i, 1.25 + i, 0.25 + i, 0.35 + i, 0, 1.0)
                for vec, num in zip((0x110, 0x130, 0x150, 0x170, 0x190, 0x1C0), values):
                    addr = q.get(q.get(q.scale + vec) + i * 8)
                    q.put(addr + 8, bits(num) if isinstance(num, float) else num)
            # CH input coupling and trigger filtering are separate controls.
            selector = (AC, 10477)[shape] if src == 2 and ac else (DC, 10067, 10075)[shape]
            q.filt = selector
            q.u.mem_write(q.settings, b"\xcd" * 0x700)
            q.route(q.names[src], rise, z, selector)
            q.call(0x2931C0, q.scale, q.status)
            assert q.get(q.status + 8, 4) == 0
            center, base = (fp(q.updated[k]) for k in (0x17C70, 0x17D40))
            assert model[:4] == [actual, offset, center, base], (row, model, center, base)
            lower, upper = q.evaluate(src, rise, actual, base, level, True, nominal, center,
                                      levels, width_v=width, reject_high=shape == 1)
            assert q.get(q.status + 8, 4) == 0
            assert struct.unpack("<9I", q.u.mem_read(q.settings + 0x3A8, 36)) == (
                lower, upper, 2, rise, 2, src, 0xCDCDCDCD, 0, words[4])
            assert words[:4] == [src, shape, 1 << src, selector]
            assert words[6:12] == [rise, rise ^ (selector == 10067), int(shape == 1), code, lower, upper]
            assert words[5] == (2, 1, 3)[shape]
            assert model[4:] == [q.thresholds[1], q.thresholds[0]]
            n += 1
            digest.update(struct.pack("<12I", *words[:12]))
            if width == 0.0:
                relay, impedance, _, selected = struct.unpack(
                    "<4I", self.inputs.evaluate(src, z, ac, filt, int(src != 2), src,
                                               trigger_coupling=selector))
                assert (relay, impedance, selected) == (ac, z, 1), (row, relay, impedance, selected)
                if z == HIGH_Z and not filt:
                    assert src == 2
                key = (src, selector, rise)
                if key not in kernels and z == HIGH_Z:
                    kernels[key] = self.check_kernel(tdc, words)
        assert len(kernels) == 22
        return dict(plans=n, inputChecks=n // 2, routeCommits=len(kernels),
                    checkedWritesAndWaits=sum(kernels.values()), commands=digest.hexdigest())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("calculator", type=Path)
    parser.add_argument("--table", action="append", default=[], type=Path)
    args = parser.parse_args()
    # NI rejects binding the same analog channel twice to one graph.
    # Start a separate virtual device for each calibration payload.
    runs = {"synthetic": Check(args.directory).compare(args.calculator, virtual_table())}
    for path in args.table:
        assert path.is_file() and path.stat().st_size <= 1024 * 1024
        report = json.loads(path.read_bytes())
        card, version = report["card"], report["version"]
        assert card in ("A", "B") and type(version) is int and version >= 90
        name = f"v{version}-{card}"
        assert name not in runs
        data = validate(report, card, report["registryID"], version)
        runs[name] = Check(args.directory).compare(args.calculator, data)
    result = dict(offline=True, hardwareAccess=False, externalSignalVerified=False,
                  niScope="26.8.0", sources=["CH0", "CH1", "TRIG"], runs=runs)
    print(json.dumps(result, indent=2, sort_keys=True, allow_nan=False))


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Requires Python assertions.")
    main()
