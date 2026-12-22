"""Trace phase and TClk settings of NI-SCOPE 26.8 in private emulated memory.

No driver is called. The emulated builders get explicit test attributes. The
runtime constructs and looks up keys itself. No EEPROM payload is required.
Only the two scalar phase coefficients of each optional saved calibration are
presented to the clock model. Absolute timing is never inferred.
"""
import argparse
import io
import json
import math
from pathlib import Path
import re
import struct

from elftools.elf.elffile import ELFFile
from trace_calibration import Expert, Runtime, Machine, READ_EXEC, STACK, TOPAZ, regid, rax, rip
from trace_edge_levels import Builder, bits, fp
from trace_probe_route import DMF


# tEEPromID, type, logical offset, field name in the device expert
KEYS = {
    37: (7, 8120, 'VCXOPhaseDacSlope'),
    38: (1, 8124, 'VCXOPhaseDacZero'),
}
ALTERNATE = {127: 'VCXOPhaseDacSlope10M', 128: 'VCXOPhaseDacZero10M'}


class PhaseKeys(Runtime):
    def __init__(self, blob):
        self.found = {}
        super().__init__(blob)

    def typed(self, u, addr, *args):
        super().typed(u, addr, *args)
        key, offset, desc = (self.arg(i) for i in range(1, 4))
        field = self.get(key + 8, 4)
        # The two-channel Topaz map does not register the extra 10M keys.
        assert field not in ALTERNATE
        if field in KEYS:
            tag, location, _ = KEYS[field]
            assert field not in self.found and offset == location
            assert struct.unpack('<III', u.mem_read(desc + 0x70, 12)) == (4, 4, tag)
            self.found[field] = offset

    def resolved(self, u, _addr, *_):
        node = u.reg_read(regid('r12'))
        tag, offset, _ = KEYS[self.pending]
        assert not self.get(node + 0x340, 4) and self.get(node + 0x258, 4) == offset
        assert self.get(node + 0x250, 4) == tag and self.get(node + 0x268, 4) == 87
        self.defaults[self.pending] = self.get(node + 0x1d8, 4)
        self.put(node + 0x1d8, self.sentinel, 4)
        self.pending = None

    def verify(self):
        assert self.found == {f: v[1] for f, v in KEYS.items()}
        self.hook(0x941aa, self.resolved)
        self.defaults = {}
        key, pair = self.allocate(0xb8), self.allocate(64)
        self.put(pair + 8, pair + 16)
        for field, (tag, offset, name) in KEYS.items():
            self.u.mem_write(pair + 16, name.encode() + b';\0')
            self.put(pair, field, 4)
            self.call(0x16eee0, key, pair)
            self.sentinel = offset + (0x3f800000 if tag == 7 else 0x10000000)
            self.pending = field
            slot = 0xd0 if tag == 7 else 0x98
            self.call(self.get(self.get(self.obj) + slot), self.obj, key, self.status)
            value = self.u.reg_read(regid('xmm0') if tag == 7 else rax)
            assert self.pending is None and value & 0xffffffff == self.sentinel
        return self.defaults


def dbits(x):
    return struct.unpack('<I', struct.pack('<f', x))[0]


def single(value):
    return struct.unpack('<f', struct.pack('<I', value))[0]


# Public header name (when exposed), registration block, public and internal IDs,
# payload type from the DMF registration, entry in the common attribute bank.
ATTR = (
    ('OSCILLATOR_PHASE_DAC_VALUE', 0xdc65e, 0xdc679, 0x118c99, 0x198a, 1, 0x1f48),
    ('SAMP_CLK_TIMEBASE_RATE', 0xdc6dc, 0xdc6f7, 0x118c88, 0x1303, 4, 0x7680),
    ('REF_CLK_RATE', 0xdc9b5, 0xdc9d0, 0x118c8a, 0x1315, 4, 0x7ef0),
    (None, 0xdc988, 0xdc9a3, 0x10c957, 0x198f, 4, 0x7320),
)


def attributes(root):
    lib = root / 'files/usr/lib/x86_64-linux-gnu'
    header = (root / 'files/usr/include/niScope.h').read_text(encoding='latin1')
    data = (lib / 'libniscopedmf2u.so.26.8.0').read_bytes()
    m = Machine(data, DMF)
    m.u.mem_map(0xdc000, 0x1000, READ_EXEC)
    m.u.mem_write(0xdc000, data[0xdc000:0xdd000])
    for name, start, end, code, internal, kind, _ in ATTR:
        if name:
            typ = 'ViInt32' if kind == 1 else 'ViReal64'
            pattern = rf'^#define\s+NISCOPE_ATTR_{name}\s+.*//\s*{code}\s+\(0x{code:x}\),\s*{typ}\s*$'
            assert len(re.findall(pattern, header, re.M)) == 1
        m.run(start, end)
        assert [m.arg(i) for i in range(1, 5)] == [code, internal, 1, kind]


def methods(blob):
    elf = ELFFile(io.BytesIO(blob))
    rel = elf.get_section_by_name('.rela.dyn')
    symbols = {i: x['st_value'] for i, x in enumerate(elf.get_section(rel['sh_link']).iter_symbols())}
    v = {a: (b if t == 8 else symbols[t >> 32] + b)
         for a, t, b in struct.iter_unpack('<QQq', rel.data())}
    result = {}
    for name, table, addr in (
        ('LizardReferenceClockSettings', 0x4903d0, 0x270320),
        ('LizardVCXOPhaseDACSettings', 0x490520, 0x270370),
        ('TomicTClkClockingSettings', 0x4a7578, 0x372b80),
        ('LizardMultipleTClkTimebaseAdjustmentSettings', 0x4906e0, 0x26b650),
    ):
        label = v[v[table - 8] + 8]
        assert ('t' + name + 'BuilderE').encode() in blob[label:label + 90].split(b'\0')[0]
        assert v[table + 0x58] == addr
        result[name] = addr
    return result


# The device expert registers each dependency in one of two banks.
# Use a distinct namespace for the settings bank to avoid aliasing.
SET = 0x20000
REF, PHASE, TCLK, TICKS = 0xbe0, 0xfb0, 0x92f8, 0x9548
PORTS = {
    REF: (0x16590, 0x8200, 0x17870, 0x7ef0, 0xb7e8, 0x7ff8, 0x8100, 0x16720,
          0x167e8, SET + 0x41d0, SET + 0x4298, SET + 0x4360, SET + 0x48d8),
    PHASE: (0x1f48, 0xb0b8, 0x172e8, SET + 0x48d8, 0x7320, 0x7428, 0xc250, 0xc148,
            0x16590, 0x9430, 0xf388, 0xf488, 0x12538, 0x1a060, 0x1a130,
            SET + 0x4e50, SET + 0x4f18, SET + 0x4fe0, SET + 0x50a8, SET + 0x5238, SET + 0x5170),
    TCLK: (0x16590, 0x167e8, 0x16720, 0x7578, 0x1a130),
    TICKS: (0xc460, 0xc358, 0x7680, 0x9430, SET + 0x53c8),
}
SLOTS = {
    REF: (0xe0, 0xe8, 0xf0, 0x100, 0x110, 0x120, 0x128, 0x130, 0x138, 0x148, 0x150, 0x158, 0x160),
    PHASE: (0xe8, 0xf8, 0x100, 0x178, 0x110, 0x120, 0x130, 0x138, 0x140, 0x148, 0x150, 0x158, 0x160,
            0x168, 0x170, 0x188, 0x198, 0x1a8, 0x1b0, 0x1b8, 0x1c0),
    TCLK: (0xe0, 0xe8, 0xf0, 0xf8, 0x100),
    TICKS: (0xe8, 0xf8, 0x100, 0x108, 0x110),
}

# Widths at publication. The request object (e.g. +0x1f48) also has a
# desired-value accessor independent of its readback.
WIDTH = {
    0x1f48: 4, 0xb0b8: 4, 0x7ef0: 8, 0xb7e8: 8, 0x1a060: 8, 0x1a130: 8, 0xc460: 8,
    SET + 0x41d0: 8, SET + 0x4298: 8, SET + 0x4360: 8, SET + 0x48d8: 4, SET + 0x4e50: 2,
    SET + 0x4f18: 4, SET + 0x4fe0: 4, SET + 0x50a8: 4, SET + 0x5238: 4, SET + 0x5170: 8,
    SET + 0x53c8: 4,
}


class Refused(Exception):
    """Execution reached the indicated NI error branch before diagnostics."""


class Settings(Builder):
    def __init__(self, blob):
        super().__init__(blob)
        self.dispatch = dict(zip((REF, PHASE, TCLK, TICKS), methods(blob).values(), strict=True))
        self.params = self.allocate(0xe00)
        self.parent = self.allocate(0x9800)
        self.bank = self.allocate(SET + 0x6000)
        self.eeprom = self.allocate(0x100)
        self.put(self.eeprom, self.access)
        self.put(self.parent + 0x160, self.bank + SET)
        self.nodes, self.clients, self.keys = {}, {}, {}
        for fields in PORTS.values():
            for field in fields:
                self.put(self.bank + field, self.access)
        self.check_registration()
        self.hook(0x2461d0, self.header)
        self.piece(0x1e8c58, 0x1e8c77)
        self.piece(0x1e8cb7, 0x1e8cdf)
        self.call(0x26d3f0, *(self.arg(i) for i in range(6)))
        self.piece(0x356dae, 0x356de4)
        self.call(0x26e0b0, *(self.arg(i) for i in range(5)))
        for owner, fields in PORTS.items():
            for offset, field in zip(SLOTS[owner], fields, strict=True):
                assert self.get(self.parent + owner + offset) == self.nodes[owner, field]
        assert self.get(self.parent + PHASE + 0x1c8) == self.get(self.parent + REF + 0x168) == self.eeprom
        for addr in (0x27043e, 0x271248, 0x37285d, 0x372a50):
            self.hook(addr, self.refused)
        assert self.get(0x3729b9, 4) == 0xfffcbb14 and self.get(0x372b42, 4) == 0xfffcf1fb

    def piece(self, start, end):
        for name, value in (('rsp', STACK - 8), ('rbx', self.parent), ('rbp', self.params),
                            ('r12', self.bank), ('r13', self.status), ('r15', self.eeprom)):
            self.u.reg_write(regid(name), value)
        self.run(start, end, 5000)

    def check_registration(self):
        entries = [(0x1bc497, 0x1bc4af, 0xf0), (0x1be29c, 0x1be2b3, 0xf8),
                   (0x1be44e, 0x1be45a, 0xf8), (0x1be26b, 0x1be286, 0xf8)]
        other = [(0x1beec5, 0x1beed7, 0xf0, 0x3059, 0xc148),
                 (0x1beee8, 0x1beefe, 0xf8, 0x305a, 0xc250),
                 (0x1bef0c, 0x1bef27, 0xf8, 0x305b, 0xc358),
                 (0x1bef36, 0x1bef50, 0xf8, 0x305c, 0xc460),
                 (0x1bebda, 0x1bebec, 0xf0, 0x29d2, 0x9430)]
        for a, attr in zip(entries, ATTR, strict=True):
            other.append((*a, attr[4], attr[6]))
        for start, end, offset, number, port in other:
            self.u.reg_write(regid('r14'), self.bank)
            self.u.reg_write(regid('rbx'), self.bank)
            self.u.reg_write(regid('rsp'), STACK - 8)
            self.run(start, end)
            assert self.arg(0) == number and self.arg(1) + offset == self.bank + port

    def header(self, *_):
        obj = self.arg(0)
        assert obj - self.parent in PORTS and (self.arg(1), self.arg(2)) == (self.params, self.status)
        self.put(obj + 0xd8, self.params)
        self.put(obj + 0xd0, 1, 4)
        self.ret()

    def ext(self, u, addr, *_):
        assert addr == 0x150310 and 'tEEPromID' in self.proxies[addr]
        key = self.get(self.arg(1), 4)
        name = ALTERNATE[key] if key in ALTERNATE else KEYS[key][2]
        expected = (name + ';\0').encode()
        assert bytes(u.mem_read(self.get(self.arg(1) + 8), len(expected))) == expected
        self.keys[self.arg(0)] = key
        self.ret(self.arg(0))

    @staticmethod
    def refused(_u, addr, *_):
        raise Refused(addr)

    def proxy(self, u, addr, *_):
        p, n = self.arg(0), addr - 0x600000
        if self.bank <= p < self.bank + SET + 0x6000:
            owner, field = self.arg(1) - self.parent, p - self.bank
            assert n in (0x10, 0x18, 0x20) and self.arg(2) == self.status and field in PORTS[owner]
            assert (owner, field) not in self.nodes
            x = self.allocate(0x20)
            self.put(x, self.access)
            self.nodes[owner, field] = x
            self.clients[x] = field
            return self.ret(x)
        if p == self.eeprom:
            key = self.keys[self.arg(1)]
            self.keys_seen.append(key)
            if n == 0xd0:
                assert key in (37, 127)
                if self.arg(2) != self.status:
                    assert key == 127
                    if self.missing:
                        self.put(self.arg(2) + 8, 0xffffffff, 4)
                u.reg_write(regid('xmm0'), self.cal[key])
                return self.ret()
            assert n == 0x98 and key in (38, 128) and self.arg(2) == self.status
            return self.ret(self.cal[key])
        field = self.clients[p]
        if n == 0x20 and self.arg(2) == self.status and field in WIDTH and self.arg(1) != self.status:
            value = self.get(self.arg(1), WIDTH[field])
            self.store(field, value)
            self.outputs.append((field, value))
            return self.ret()
        if n == 0x30:
            assert self.arg(1) == 1 and self.arg(3) == self.status
            assert field in (0x7320, 0x7428, 0xc250) and self.get(self.arg(2)) == 0
            self.released.append(field)
            return self.ret()
        assert self.arg(1) == self.status, (hex(n), hex(field))
        if n == 0x50:
            assert field == 0x1f48
            return self.ret(0)  # No DAC override in automatic mode.
        if n == 0x38 and field == 0x8200:
            return self.ret(0)  # No manual selection of the alternate key pair.
        assert n in (0x20, 0x28, 0x38, 0x40)
        self.reads.append((field, n))
        return self.ret(p + 8)

    def store(self, field, value):
        for (owner, f), x in self.nodes.items():
            if f == field:
                self.put(x + 8, value)
        self.values[field] = value

    def reset(self, slope, zero):
        self.cal = {37: slope, 38: zero, 127: 0, 128: 0}
        self.missing = True
        self.values, self.outputs, self.keys_seen, self.released, self.reads = {}, [], [], [], []
        for x in self.clients:
            self.put(x + 8, 0)

    def run_node(self, owner, fields):
        for field, value in fields.items():
            assert (owner, field) in self.nodes
            self.store(field, bits(value) if isinstance(value, float) else value)
        self.call(self.dispatch[owner], self.parent + owner, self.status)


def profile(blob):
    if len(blob) != 28672:
        raise ValueError('expected two verified calibration blocks')
    raw, zero = struct.unpack_from('<II', blob, KEYS[37][1])
    slope = single(raw)
    if not (0 < zero < 0xffff and math.isfinite(slope) and slope > 0):
        raise ValueError('invalid phase coefficients')
    step = int(1e18 / slope + 0.5)
    if not 0 < step < 1 << 32:
        raise ValueError('invalid phase increment')
    return raw, zero, step


def calibrations(archive, version):
    from verify_calibration import validate
    from hashlib import sha256
    directory = archive / f'verified-v{version}'
    if directory.is_symlink() or not directory.is_dir():
        raise ValueError('expected a local, verified session directory')
    manifest = directory / f'v{version}-session.json'
    if manifest.is_symlink() or not manifest.is_file():
        raise ValueError('missing session')
    session = json.loads(manifest.read_bytes())
    assert session['probeVersion'] == version and len(set(session['ids'])) == 2
    for card, rid in zip('AB', session['ids'], strict=True):
        path = directory / f'v{version}-{card}-calibration.json'
        if path.is_symlink() or not path.is_file() or path.stat().st_size > 131072:
            raise ValueError('missing or invalid calibration report')
        numeric = validate(json.loads(path.read_bytes()), card, rid, version)
        digest = sha256(numeric).hexdigest()
        assert digest == session['calibration'][card]['sha256']
        yield card, digest, profile(numeric)


def setup(m, raw, zero, *, alternate=False):
    m.reset(raw, zero)
    if alternate:
        # Control only. A separate proxy advertises the optional 10 MHz
        # pair. The two-channel Topaz key map never contains this pair.
        m.missing = False
        m.cal[127], m.cal[128] = dbits(4e13), 30500
    m.run_node(REF, {0x16590: 0, 0x17870: 1, 0x7ff8: 0., 0x8100: 0., 0x16720: 0, 0x167e8: 0})
    assert m.keys_seen == [127] and m.values[SET + 0x48d8] == int(alternate)
    assert m.values[SET + 0x41d0] == 10000000
    assert m.values[0x7ef0] == m.values[0xb7e8] == bits(1e7)


def phase(m, primary, secondary, rate=1.25e9):
    m.run_node(PHASE, {0x172e8: rate, 0x7320: primary, 0x7428: secondary, 0xc148: 0, 0x16590: 0})
    total = primary + secondary
    assert fp(m.values[0x1a130]) == primary and fp(m.values[0x1a060]) == total
    signed = math.copysign(math.floor(abs(total) * 1e18 + 0.5), total)
    assert m.values[SET + 0x5170] == int(signed) & 0xffffffffffffffff
    assert m.values[0x1f48] == m.values[SET + 0x4e50] == 0xffff
    if m.missing:
        assert m.keys_seen == [127, 38, 37]
        expected = (m.cal[38], int(1e18 / single(m.cal[37]) + 0.5))
    else:
        assert m.keys_seen == [127, 128, 127]
        expected = (30500, 25000)
    pair = (m.values[SET + 0x4f18], m.values[SET + 0x4fe0])
    assert pair == expected
    return pair


def reject(where, func, *args):
    try:
        func(*args)
    except Refused as exc:
        assert exc.args == (where,), (hex(where), exc.args)
        return
    raise AssertionError(f'expected refusal at {where:#x}')


def exercise(m, raw, zero):
    for delay in (0., 20e-15, -20e-15, 80e-12, -80e-12, 0.75e-18, -0.75e-18, 1e-9, -1e-9):
        setup(m, raw, zero)
        pair = phase(m, 0., delay)
        m.run_node(TCLK, {})
        assert m.reads[-1] == (0x1a130, 0x20)
    setup(m, raw, zero, alternate=True)
    phase(m, 0., 20e-15)
    m.run_node(TCLK, {})
    for delta in (1e-20, 20e-15, 1. / 1.25e9):
        for sign in (-1, 1):
            setup(m, raw, zero)
            # Even cancellation of the sum leaves the first request visible
            # to the Tomic TClk validation step.
            phase(m, sign * delta, -sign * delta)
            reject(0x372a50, m.run_node, TCLK, {})
    for sign in (-1, 1):
        setup(m, raw, zero)
        reject(0x27043e, phase, m, sign * 800.01e-12, 0.)
    for mode, first, second in ((2, 0, 0), (2, 1, 0), (2, 0, 1), (0, 1, 1)):
        setup(m, raw, zero)
        phase(m, 0., 0.)
        args = (TCLK, {0x16590: mode, 0x167e8: first, 0x16720: second})
        if mode == 2 and (first or second):
            reject(0x37285d, m.run_node, *args)
        else:
            m.run_node(*args)
    return pair


def tick_cases(m):
    # Independent timebase node. Counts here are clock periods, not
    # attoseconds or phase DAC codes.
    rate = 1.25e9
    cases = []
    for duration_ps, expected in ((0, 0), (399, 0), (400, 1), (1199, 1), (1200, 2),
                                   (2000, 3), (5999, 7), (6000, 0), (6400, 0), (6820, 9)):
        m.reset(0, 0)
        m.run_node(TICKS, {0x7680: rate, 0xc358: duration_ps * 1e-12, 0x9430: 8})
        assert fp(m.values[0xc460]) == 1. / rate
        count = m.values[SET + 0x53c8]
        assert not m.keys_seen and count == expected, (duration_ps, count)
        cases.append([duration_ps, count])
    return cases


def check(root, saved=()):
    attributes(root)
    lib = root / 'files/usr/lib/x86_64-linux-gnu'
    expert = (lib / 'libnihsdeu.so.26.8.0').read_bytes()
    runtime = PhaseKeys((lib / 'libnihsdru.so.26.8.0').read_bytes())
    runtime.generate(Expert(expert).make(TOPAZ, True))
    defaults = runtime.verify()
    assert defaults == {37: 1382601893, 38: 750}
    model = Settings(expert)
    for slope in (1e13, 4e13, 5.3997e13, 5.3982e13, 7.994e13, 8e13):
        raw = dbits(slope)
        setup(model, raw, 10000)
        phase(model, 0., 0.)
    exercise(model, dbits(4e13), 30183)
    result = dict(device='Topaz', driver='26.8', source='emulatedSettings',
                  methods={k: hex(v) for k, v in methods(expert).items()},
                  referenceHz=10000000, sampleRateHz=1250000000,
                  phaseKeys=[dict(id=f, name=n, offset=o, typeID=t) for f, (t, o, n) in KEYS.items()],
                  optional10MHzKeysRegistered=False, lookupOrder=[127, 38, 37],
                  automaticDAC=65535, tickCountByDelayPS=tick_cases(model),
                  hardwareWrites=0, phaseApplied=False, timebaseVerified=False, synchronized=False,
                  cards={})
    for card, digest, (raw, zero, step) in saved:
        assert exercise(model, raw, zero) == (zero, step)
        result['cards'][card] = dict(tableSHA256=digest, slopeFloatBits=f'{raw:08x}',
                                     zero=zero, stepAS=step)
    return result


def main():
    if not __debug__:
        raise SystemExit('requires runtime assertions')
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('root', type=Path)
    parser.add_argument('archive', nargs='?', type=Path)
    parser.add_argument('version', nargs='?', type=int)
    args = parser.parse_args()
    if (args.archive is None) != (args.version is None):
        parser.error('specify both archive and session version or neither')
    saved = () if args.version is None else calibrations(args.archive, args.version)
    output = check(args.root, saved)
    if args.version is not None:
        output['probeVersion'] = args.version
    print(json.dumps(output, indent=2, sort_keys=True, allow_nan=False))


if __name__ == '__main__':
    main()
