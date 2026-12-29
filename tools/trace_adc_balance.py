"""Check two-input Tomic ADC balance with the pinned Linux NI-SCOPE 26.8.

The only data entering the NI routines are simulated attribute values, core
amplitudes and angles. No IO, persistence or template fit is executed. The
expert and calibration images are evaluated on separate virtual CPUs.
"""
import io
import math
from pathlib import Path
import struct
import sys

from elftools.elf.elffile import ELFFile

from trace_calibration import STACK, regid, rip, rsp
from trace_offset_builder import Offset
from trace_selector_binding import Selector
from trace_tomic_limits import Limits


def bits(x):
    return struct.unpack('<Q', struct.pack('<d', x))[0]


def value(x):
    return struct.unpack('<d', struct.pack('<Q', x & ((1 << 64) - 1)))[0]


class CoreOrder(Offset):
    """Run tTopazADCUsePerChannelBuilder with both paired inputs enabled."""
    def __init__(self, blob):
        super().__init__(blob)
        assert self.get(0x4a6230 + 0x58) == 0x35c180
        self.put(self.params + 0x300, 2, 4)
        self.dep_value(0x100, 0)
        self.results = {}
        self.ports = {}
        for port in (0xe0, 0x108, 0x128):
            ids = self.allocate(16)
            self.put(self.obj + port, ids)
            for ch in range(2):
                token = port + 0x400 + ch * 8
                self.dep_value(token, int(port == 0xe0))
                self.put(ids + 8 * ch, self.dep[token])
                self.ports[token] = port, ch

    def proxy(self, u, ip, *args):
        key = self.getters[self.arg(0)]
        if key == 0x100:
            assert ip == 0x600020 and self.arg(1) == self.status
            return self.ret(self.dual)
        port, ch = self.ports[key]
        if port == 0xe0:
            return super().proxy(u, ip, *args)
        assert ip == 0x600020 and self.arg(2) == self.status
        p = self.arg(1)
        if port == 0x108:
            result = self.get(p, 4)
        else:
            start = self.get(p)
            assert self.get(p + 8) - start == 8
            result = self.get(start, 4), self.get(start + 4, 4)
        assert (port, ch) not in self.results
        self.results[port, ch] = result
        self.ret()

    def ext(self, u, addr, *args):
        if addr != 0x14f260:  # memmove is also hooked by Offset
            super().ext(u, addr, *args)

    def sample(self):
        # Filter the real 56-byte descriptor list from tTomicAttributes.
        first, limit = (self.get(self.table + k) for k in (8, 16))
        descriptors = b''.join(self.u.mem_read(p, 56) for p in range(first, limit, 56)
                               if self.get(p + 8, 4) == 4)
        assert len(descriptors) == 112
        array = self.allocate(len(descriptors))
        self.u.mem_write(array, descriptors)
        self.put(self.dual + 8, array)
        for k in (16, 32):
            self.put(self.dual + k, array + len(descriptors))
        self.call(0x35c180, self.obj, self.status)
        pairs = [(self.results[0x108, i], self.results[0x128, i]) for i in range(2)]
        assert pairs == [(0, (0, 1)), (2, (2, 3))]
        return pairs


class Balance(Limits):
    """Execute parameter, lane selection, residual and DAC update branches."""
    def __init__(self, directory):
        super().__init__(directory)
        self.check_defaults()
        # Verify the branch targets used below belong to the two-input manager.
        path = directory / 'files/usr/lib/x86_64-linux-gnu/libnihsdcu.so.26.8.0'
        rela = ELFFile(io.BytesIO(path.read_bytes())).get_section_by_name('.rela.dyn')
        vt = {r['r_offset']: r['r_addend'] for r in rela.iter_relocations()}
        assert [vt[0x17a070 + k] for k in (0x60, 0x148, 0x150, 0x158, 0x178)] == [
            0xf9bd0, 0x109c00, 0x113870, 0x11d7b0, 0x115c70]
        assert [self.get(self.obj + k, 4) for k in (0x510, 0x514, 0x518)] == [1023] * 3
        self.tone = value(self.get(self.obj + 0x520))
        assert self.tone == 193.7e6
        assert tuple(value(self.get(self.obj + k)) for k in (0x548, 0x550)) == (.008, .0005)
        assert tuple(value(self.get(k)) for k in (0x137818, 0x137820)) == (3e-14, .0002)
        self.manager = m = self.allocate(0x2000)
        self.channels = self.allocate(32)
        vt = self.allocate(0x400) + 0x80
        self.put(m, vt)
        self.put(vt + 0x158, 0x11d7b0)
        self.put(vt + 0x178, 0x115c70)
        self.put(m + 0xea8, self.obj)
        self.put(m + 0xa0, 2, 4)
        self.put(m + 0xa8, self.channels)
        self.put(m + 0xd8, self.allocate(64))
        self.log = []
        for a in (0x61930, 0x61fc0, 0x61ca0, 0x636c0):
            self.hook(a, self.write)
        self.hook(0x115c70, lambda *_: self.ret())  # diagnostics
        self.hook(0x4f3c0, lambda *a: self.copy(*a, fill=True))
        self.hook(0xf9f73, self.existing)
        self.data = self.allocate(16)
        self.delta = self.allocate(8)
        self.index = self.allocate(4)

    def write(self, u, ip, *_):
        assert self.arg(0) == self.manager + 0x5a8
        ch = {self.channels: 0, self.channels + 16: 1, self.manager + 0xc8: None}[self.arg(2)]
        if ip == 0x61930:
            number = value(u.reg_read(regid('xmm0')))
            assert self.arg(4) == self.status
        else:
            number = self.arg(4)
            assert self.arg(5) == self.status
        self.log.append((ch, self.arg(3), number))
        self.ret()

    def at(self, pc, end, **regs):
        for k, v in regs.items():
            self.u.reg_write(regid(k), v)
        self.run(pc, end, 10000)

    def existing(self, u, *_):
        # Substitute synthetic current settings at the attribute read.
        u.reg_write(regid('xmm1'), 475 + u.reg_read(regid('rbx')))
        u.reg_write(rip, 0xfa012)

    def trim_pair(self, kind, ref, lanes, slot, reference):
        # Feed the expert's real reference key, core list and paired mode
        # to the manager. End before publishing or updating any attributes.
        sp = STACK - 0x1600
        pair = self.allocate(8)
        self.u.mem_write(pair, struct.pack('<2I', *lanes))
        dst = self.allocate(40)
        self.put(slot, dst)
        self.put(slot + 24, dst + 40)
        self.put(sp + 0x18, kind, 4)
        self.put(sp + 0x1c, ref, 4)
        self.put(sp + 0x28, reference)
        self.put(sp + 0x40, pair)
        self.put(sp + 0x48, pair + 8)
        self.at(0xf9ec7, 0xfa1fb, rsp=sp, r12=slot, rbx=self.status, r8=4, r13=self.manager)
        assert self.get(slot + 8) == dst + 20
        for i, p in enumerate((reference, dst)):
            lane = lanes[i]
            assert struct.unpack('<5I', self.u.mem_read(p, 20)) == (
                0x1a50 + 4 * kind + lane, 475 + lane, lane, i, (0, 2, 1, 3)[lane])
        return dst

    def prepare(self, ch, ref, lanes):
        m = self.manager
        self.log.clear()
        # Parameter loads and actual dispatch, omitting session bookkeeping.
        self.at(0x109c5e, 0x109c7f, rsp=STACK - 8, rax=self.get(m), rbx=m)
        self.at(0x10a04e, 0x10a128, r8=self.get(m), r12=self.status)
        self.at(0x10a128, 0x10a137, rsi=1)  # 2.5 GS/s entry of paired configuration
        self.at(0x10a31d, 0x11daa0, rbp=ch)
        self.sp = sp = self.u.reg_read(rsp)
        self.fs = value(self.get(sp + 0x18))
        assert self.fs == 2.5e9
        assert self.get(sp + 0x30) == bits(self.tone)
        assert self.arg(1) == ch and self.arg(2) == 1 and self.arg(4) == sp + 0x120
        self.at(0x11db55, 0x11db6c)
        assert self.arg(1) == ch and self.arg(2) == 0 and self.arg(4) == sp + 0x140
        self.gain = self.trim_pair(1, ref, lanes, sp + 0x120, sp + 0x100)
        self.phase = self.trim_pair(0, ref, lanes, sp + 0x140, sp + 0x100)
        self.at(0x11dc21, 0x11e038, rsp=sp, rbx=m, r14=1, r15=self.status, r12=ch)
        # Channel name and driver property registration are not modeled.
        self.at(0x11e10a, 0x11e32f)
        assert self.get(sp + 0x58, 4) == 2
        self.at(0x11fa69, 0x1103e3)  # fresh frequency measurement, before fetching
        assert self.log == [(i, k, v) for i in range(2) for k, v in (
            (0x17dd, .275 + .631 / 2), (0x17de, .275 - .631 / 2),
            (0x1803, -1.), (0x62, 50.), (0x1952, 0))] + [
            (None, 0x1309, 1), (None, 0x190a, 10427), (None, 0x1969, 10472),
            (ch, 0x1952, 1), (None, 0x1419, 0x2773), (None, 0x1423, 10280),
            (None, 0x1422, .25), (None, 0x1a54 + lanes[1], 512),
            (None, 0x1a50 + lanes[1], 512), (None, 0x190a, 10424),
            (None, 0x1310, 1 << 20), (None, 0x1445, 1 << 19), (None, 0x1344, self.fs / 2)]
        return self.log[12][2]

    def evaluate(self, phase, before, a, b, hz):
        # Start after the NI fit. Both values, the measured frequency and
        # the sample period of a single core are synthetic. Core 0 of the
        # pair is the anchor. Only its partner may be balanced.
        sp = self.sp
        p = self.phase if phase else self.gain
        self.put(p + 4, before, 4)
        for x, y in ((0x8, self.data), (0x38, self.data), (0x28, self.index),
                     (0xa0, self.delta), (0x20, self.delta), (0xe8, bits(2 / self.fs))):
            self.put(sp + x, y)
        self.put(self.index, 1, 4)
        self.put(self.data, bits(a))
        self.put(self.data + 8, bits(b))
        self.at(0x11e35f, 0x11e3eb, rbx=self.manager, rsp=sp, r15=self.status, r14=2, xmm1=bits(hz))
        if phase:
            self.at(0x11f58f, 0x11f784)
            accepted = bool(self.u.reg_read(regid('r14')))
            if not accepted:
                self.at(0x11f830, 0x11f8a1, rsi=p, r14=self.delta, rcx=0)
        else:
            self.at(0x11e6a3, 0x11e775)
            accepted = bool(self.u.reg_read(regid('r8')))
            if not accepted:
                self.at(0x11f940, 0x11f9ac, rsi=p, r14=self.delta, rdx=0)
        return self.get(p + 4, 4), accepted, value(self.get(self.delta))


def verify(folder):
    expert = (folder / 'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes()
    pairs = CoreOrder(expert).sample()
    selector = Selector(expert)
    q = Balance(folder)
    total = accepted = outside = 0
    for ch, (ref, lanes) in enumerate(pairs):
        assert selector.select(q.prepare(ch, ref, lanes), (10050, 10050)) == 1
        for phase in (False, True):
            for hz in (193.4e6, 193.7e6, 193.95e6):
                for before in (0, 1, 511, 512, 1022, 1023):
                    for x in (-3, -1.001, -1, -.999, -.01, 0, .01, .999, 1, 1.001, 3, 1000):
                        limit = .008 if phase else .0005
                        if phase:
                            # Exercise wraparound on both sides of 180 degrees.
                            a = 174 if before % 2 else -173
                            target = (1 / q.fs) * hz * 360
                            b = (a + target - x * limit + 180) % 360 - 180
                            delta = target - ((b - a + 180) % 360 - 180)
                        else:
                            a = 2.
                            b = a * (1 - x * limit)
                            delta = 1 - b / a
                        actual, ok, residual = q.evaluate(phase, before, a, b, hz)
                        assert math.isclose(delta, residual, abs_tol=1e-13)
                        assert ok == (abs(delta) <= limit)
                        change = delta * (1 / (3e-14 * hz * 360)) if phase else delta / .0002
                        wanted = before if ok else min(1023, max(0, math.floor(before + change + .5)))
                        assert actual == wanted, (phase, before, a, b, delta, actual, wanted)
                        total += 1
                        accepted += ok
                        outside += not ok and not 0 <= before + change <= 1023
    assert total == 864 and accepted and outside
    print(f'Tomic 2Ch ADC balance, {len(pairs)} inputs, {total} decisions, '
          f'{accepted} in tolerance, {outside} clipped, no hardware or table update')


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        sys.exit('usage: python3 tools/trace_adc_balance.py NI_LINUX_DIRECTORY')
    verify(Path(sys.argv[1]))
