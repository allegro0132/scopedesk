"""Exercise the NI Tomic two-input calibration parameter and limit checks.

Pinned Linux 26.8 virtual CPU. Execute the real parameter initializer and
branch instructions only. Supply synthetic inputs after model fitting and
stop at each diagnostic or success branch, before table or hardware updates.
"""
import io
import math
from pathlib import Path
import struct
import sys

from elftools.elf.elffile import ELFFile

from trace_calibration import Machine, STACK, READ_EXEC, regid, rip, rsp
from trace_tdc_histogram import DIGEST
from calibration_map import AC, DC, RANGES_MV


class Limits(Machine):
    def __init__(self, directory):
        blob = (directory / 'files/usr/lib/x86_64-linux-gnu/libnihsdcu.so.26.8.0').read_bytes()
        super().__init__(blob, DIGEST)
        rela = ELFFile(io.BytesIO(blob)).get_section_by_name('.rela.dyn')
        vt = {r['r_offset']: r['r_addend'] for r in rela.iter_relocations()}
        # Two-input Tomic parameter object and calibration manager.
        assert [vt[0x17a070 + k] for k in (0x40, 0x58, 0xa0, 0xb0)] == [
            0xffda0, 0xfc410, 0x109470, 0xfabf0]
        assert struct.unpack_from('<d', blob, 0x136858) == (0.035,)
        self.u.mem_map(0x4f000, 0x13a000 - 0x4f000, READ_EXEC)
        self.u.mem_write(0x4f000, blob[0x4f000:0x13a000])
        self.hook(0x126fe0, self.allocated)
        self.hook(0x126ff0, lambda *_: self.ret())
        self.hook(0x4fe60, self.copy)
        self.call(0x1052a0, self.obj)
        assert self.get(self.obj) == 0x174dc0
        init = vt[self.get(self.obj) + 0x10]
        assert init == 0x108320
        self.call(init, self.obj, 0, 0, self.status)
        # Store for threshold object and its vtable in private arena.
        self.fake = self.allocate(0x200)
        self.put(self.fake + 0x100, self.fake + 0x110)
        self.put(self.fake + 0x110, self.fake + 0x120)
        for pc in (0xfd0d5, 0xfd15b, 0xfd1e9, 0xfbd54, 0xfbb10, 0xfbdf1, 0xfbb5e,
                   0x1096b8, 0x109628, 0x1096a5, 0x10957d):
            self.hook(pc, lambda u, *_: u.emu_stop())

    def check_defaults(self):
        def read(at, fmt):
            return struct.unpack('<' + fmt, self.u.mem_read(at, struct.calcsize('<' + fmt)))

        def vector(at, expected, fmt='d'):
            start = self.get(self.obj + at)
            length = self.get(self.obj + at + 8) - start
            assert length == len(expected) * struct.calcsize(fmt)
            assert read(start, str(len(expected)) + fmt) == tuple(expected)

        vector(0x10, (20e6, 175e6, -1.))
        vector(0x30, [v / 1000. for v in RANGES_MV if v != 631])
        vector(0x50, [v / 1000. for v in RANGES_MV[:8]])
        vector(0x110, (50., 1.e6))
        vector(0x188, (DC, AC), 'I')
        vector(0x2c0, tuple(map(ord, 'PXI_Clk10')), 'I')
        vector(0x3d0, (5e9, 2.5e9))
        vector(0x3f0, (0.631,))
        assert read(self.obj + 0x240, '2I2d') == (2560, 1536, 1., 2640.)
        assert read(self.obj + 0x370, '2d') == (0.1, -0.1)
        assert read(self.obj + 0x3a8, '2d') == (1.5, 1.0)

    def execute(self, pc, **registers):
        self.u.reg_write(rsp, STACK)
        for reg, value in registers.items():
            self.u.reg_write(regid(reg), value)
        self.u.emu_start(pc, 0, count=4096)
        return self.u.reg_read(rip)

    def trigger(self, rising, middle, slope):
        self.put(STACK + 0x38, 10280 if rising else 10171, 4)
        self.u.mem_write(STACK + 0x28, struct.pack('<d', slope))
        pc = self.execute(0xfd0c3, rdx=self.obj, r14d=middle, r12=self.fake,
                          rbx=0, rdi=self.fake)
        assert pc in (0xfd0d5, 0xfd15b, 0xfd1e9)
        if pc != 0xfd1e9:
            return 'midpoint' if pc == 0xfd0d5 else 'slope'
        return self.u.reg_read(regid('r14d'))

    def offset(self, nominal, ohms, excursion, slope):
        def bits(value):
            return struct.unpack('<Q', struct.pack('<d', value))[0]
        pc = self.execute(0x109470, rdi=self.fake, rsi=self.status, xmm0=bits(nominal),
                          xmm1=bits(ohms), xmm2=bits(excursion), xmm3=bits(slope))
        return {0x1096b8:'sign', 0x109628:'span', 0x1096a5:'ok', 0x10957d:'no row'}[pc]

    def front(self, span, actual, residual):
        def bits(value):
            return struct.unpack('<Q', struct.pack('<d', value))[0]
        self.put(STACK + 0x20, bits(span))
        pc = self.execute(0xfbd30, rax=self.obj, xmm0=bits(actual), xmm1=bits(residual))
        return {0xfbd54:'offset', 0xfbb10:'large', 0xfbdf1:'small', 0xfbb5e:'ok'}[pc]


def neighbors(x):
    return math.nextafter(x, -math.inf), x, math.nextafter(x, math.inf)


def compare(q):
    levels = fronts = 0
    for rising in (False, True):
        for mid in (0,1535,1536,1537,2048,2559,2560,2561,4095):
            for slope in (*neighbors(1.), *neighbors(2640.), 2000., 2001., *neighbors(1600.)):
                result = q.trigger(rising, mid, slope)
                if not 1536 <= mid <= 2560:
                    assert result == 'midpoint'
                elif not 1. <= slope <= 2640.:
                    assert result == 'slope'
                else:
                    assert result == mid + (0 if rising else int(0.035 * slope))
                levels += 1
    for mv in RANGES_MV:
        nominal = mv / 1000.
        for measured in (*neighbors(nominal), *neighbors(nominal * 1.5), nominal * 1.25):
            for correction in (*neighbors(-0.1 * measured), *neighbors(0.1 * measured), 0.):
                expected = ('offset' if abs(correction) > 0.1 * measured else
                            'large' if measured > 1.5 * nominal else
                            'small' if measured < nominal else 'ok')
                assert q.front(nominal, measured, correction) == expected
                fronts += 1
    # Span here is an excursion during calibration. That observable cannot
    # be reconstructed from the stored offset slope alone.
    offsets = 0
    for ohms, spans in ((50, (2962,5924,11849,29622,29622,59245,23698,59245)),
                        (1000000, (2897,5793,11587,28967,28967,57934,11770,29426,58851,11849,29622))):
        for mv, span in zip(RANGES_MV, spans):
            for motion in (*neighbors(span / 4), *neighbors(-span / 4)):
                for slope in (-1., 0., 1.):
                    result = q.offset(mv / 1000., ohms, motion, slope)
                    assert result == ('sign' if slope < 0 else 'span' if abs(motion) < span / 4 else 'ok')
                    offsets += 1
        assert q.offset(0.051, ohms, 1e6, 1.) == 'no row'
    return levels, fronts, offsets


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        sys.exit('usage: python tools/trace_tomic_limits.py NI_LINUX_DIRECTORY')
    q = Limits(Path(sys.argv[1]))
    q.check_defaults()
    n, m, o = compare(q)
    print(f'Tomic manager: constructor + 8 vectors, {n} trigger {m} front-end and {o} offset checks')

