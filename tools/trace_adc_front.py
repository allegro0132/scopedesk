"""Compare the 5160 internal ADC-tone front end to virtual NI-SCOPE 26.8.

Exercise the special range and relay control separately from normal user
presets. All numeric values are synthetic, including calibration data.
The NI run is isolated in Unicorn. No card or driver is opened.
"""
from pathlib import Path
import struct
import subprocess
import sys

from trace_calibration import regid, rsp, STACK
from trace_edge_levels import Builder, bits, fp
from trace_frontend import TOPAZ, attributes, probe
from trace_frontend_commit import adc_vector, serial
from trace_joint_updates import Session
from trace_offset_builder import Offset
from trace_selector_binding import Selector
from trace_vcap import CapBuilder


class Range(Offset):
    def __init__(self, blob):
        super().__init__(blob)
        assert self.get(0x4a5fc0 + 0x58) == 0x35cfe0
        vectors = attributes(blob, TOPAZ)
        for k, vs, size in ((0x110, vectors['rangesVpp'], 8), (0x138, vectors['rangeIDs'], 4)):
            p = self.allocate(80)
            self.put(self.params + k, p)
            self.put(self.params + k + 8, p + size * len(vs))
            for i, v in enumerate(vs):
                self.put(p + i * size, bits(v) if size == 8 else v, size)
        assert fp(self.get(0x3aa7c8)) == 2.5
        self.put(self.params + 0x2a0, self.get(0x3aa7c8))  # 0x34051c
        self.put(self.obj + 0x188, 0, 4)

    def ext(self, u, pc, *args):
        if pc != 0x14f260:
            super().ext(u, pc, *args)

    def proxy(self, u, addr, *args):
        if self.getters[self.arg(0)] == 0x160:
            return self.ret(self.dual)
        return Builder.proxy(self, u, addr, *args)

    def select(self, ch, span, first, second):
        self.writes.clear()
        self.put(self.obj + 0x168, ch, 4)
        # 0x359972 binds the two global calibration flags. They must not
        # be assumed set when mapping a normal front-panel request.
        for pos, v in [(0xe8, .275 - span / 2), (0xf8, .275 + span / 2),
                       (0x100, 1.), (0x118, 0), (0x120, 50.), (0x128, 500e6),
                       (0x140, 0), (0x150, 0), (0x160, 0), (0x180, 10050),
                       (0x1a0, first), (0x1a8, second)]:
            self.dep_value(pos, v)
        self.u.reg_write(rsp, STACK)
        self.u.reg_write(regid('rdi'), self.obj)
        self.u.reg_write(regid('rsi'), self.status)
        self.run(0x35cfe0, 0x35d59d, 10000)
        assert self.writes[0x118] == self.writes[0x140]
        return fp(self.writes[0x140]), self.writes[0x150] & 0xffffffff


class Bias(Offset):
    def dep_value(self, pos, x):
        # Unlike a normal input, this uses the internal source selector.
        super().dep_value(pos, 10472 if pos == 0x110 else x)


def check(folder):
    blob = (folder / 'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes()
    ranges, bias, cap, selector = Range(blob), Bias(blob), CapBuilder(blob), Selector(blob)
    initial = selector.select(10230, (10050, 10050))
    selected = selector.select(10472, (10050, 10050))
    assert (initial, selected) == (10, 1)
    paths = []
    for ch in (0, 1):
        for first in (0, 1):
            for second in (0, 1):
                assert ranges.select(ch, 1., first, second) == (1., 17)
                assert ranges.select(ch, .631, first, second) == (
                    (.631, 19) if first or second else (1., 17))
        span, rid = ranges.select(ch, .631, 1, 1)
        for enabled in (0, 1):
            for batch in (False, True):
                actual = probe(ch, {0: rid, 0x10: 0, 0x14: 50, 0x18: 19, 0x1c: enabled}, batch)
                assert actual == (0x04081fd6dd, 2, 2650)
        bias.evaluate(ch, span, .275, 50., 500e6,
                      values={114: 48000. - ch * 200, 11: 32780 + 13 * ch, 13: .00048828125})
        cap.evaluate(ch, 631, 50, False, False, False, word=2562 + 8 * ch)
        paths.append((rid, 0, cap.writes[0x158] & 0xffff, 0, 0, 50, 19, 1,
                      bias.writes[0x1a8] & 0xffff))

    exe = Path(__file__).resolve().parents[1] / 'build/tests/adc_tone'
    native = []
    for line in subprocess.check_output([exe, '--wire']).splitlines():
        cmd, data = map(int, line.split())
        native.append((cmd or 'us', data))
    for active in (0, 1):
        session = Session(folder)
        q = session.sim.q
        base = session.sim.base
        chan = [struct.pack('<9I', *row[:7], int(ch == active), row[8])
                for ch, row in enumerate(paths)]
        adc = struct.pack('<16I', *([512, 512, 512, 7] * 4))
        trigger = struct.pack('<9I', *session.sim.trigger[:9])
        # Exclude the one-time ADC and comparator setup. Our FIFO
        # experiment retains the already verified configuration.
        first = session.apply((chan, adc, trigger, bytes(4), initial))
        steps = first[:23]
        assert first[23][0] == 0x2021710

        def change(route, release=False):
            q.p(q.cli + 4, route, 4)
            old = q.cfg
            q.cfg = q.alloc(3 * 0x74)
            q.copyfill(q.cfg, old, 3 * 0x74)
            for j in range(3):
                q.p(q.b + 0x4d0 + 8 * j, q.cfg + (3 * 0x74 if j else 0))
            if release:
                for i in range(2):
                    q.u.mem_write(q.cfg + i * 0x74, struct.pack('<9I', *base))
            adc_vector(q, adc)
            q.call(7651, q.m, q.b, q.status)
            return serial(q.section())

        steps += change(selected) + change(initial) + change(initial, release=True)
        assert steps == native[:-3], (steps, native)
        # Local startup source and saved event restoration are Mac-specific.
        assert native[-3:] == [(0x02520701, 0x80), ('us', 10000), (0x2024c, 2)]
    print(f'Tomic internal tone, 16 range cases, 8 relay cases, 2 × {len(steps)} matched actions')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        sys.exit('usage: python3 tools/trace_adc_front.py NI_LINUX_DIRECTORY')
    check(Path(sys.argv[1]))
