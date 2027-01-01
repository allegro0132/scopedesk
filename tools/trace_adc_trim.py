"""Trace PXIe-5160 ADC adjustment in three isolated NI-SCOPE virtual machines.

The expert reads synthetic inputs, the runtime observes one sentinel per
cell, and the kernel sees only a memory bus. The descriptor order and
chip addresses are checked separately. No kernel loading or device access.
"""
from pathlib import Path
import struct
import sys

from trace_offset_builder import Offset
from trace_control_keys import Controls, Expert, TOPAZ, SET, regid, rax
from trace_edge_levels import bits
from trace_frontend import Inputs
from calibration_map import RANGES_MV, trim_cell


def cell(field, adc, mode=4):
    return trim_cell(mode, field, adc)


def code(field, adc):
    return 0x1f7 + 4*(field-90) + adc


class Trim(Offset):
    def proxy(self, u, addr, *args):
        caller = self.getters[self.arg(0)]
        if caller == 0x120 and addr == 0x600020:
            return self.ret(self.dual)
        # 0x140 is the ADC offset output here. In the different builder
        # used by the base class it is a channel table dependency.
        if caller == 0x140 and addr == 0x600020:
            assert self.arg(2) == self.status
            self.writes[caller] = self.get(self.arg(1),4)
            return self.ret()
        if addr == 0x600050:
            return self.ret(int(caller in self.overrides))
        return super().proxy(u, addr, *args)

    def read(self, caller, method):
        assert caller == 0x168 and method == 0x98
        tag = self.tags[self.arg(1)]
        self.reads.append(tag)
        self.ret(code(tag['field'],tag['AdcChannel']))

    def configure(self):
        assert self.get(0x4a61a8) == 0x35cc10
        start, end = self.get(self.table+8), self.get(self.table+16)
        selected = [p for p in range(start, end, 56) if self.get(p+8,4)==self.bank_mode and self.get(p,4)<2]
        cores=2 if self.bank_mode==4 else 1
        assert [(self.get(p,4),self.get(p+4,4),self.get(p+48,4)) for p in selected] == [(0,cores,0),(1,cores,2)]
        begin = self.allocate(2*56)
        self.u.mem_write(begin, b''.join(bytes(self.u.mem_read(p,56)) for p in selected))
        self.put(self.dual+8,begin)
        self.put(self.dual+16,begin+2*56)
        self.put(self.dual+32,begin+2*56)
        self.ranges = self.allocate(16)
        self.put(self.obj+0x180,self.ranges)
        for pos in (0x120,0x130,0x140,0x150,0x160,0x168):
            self.dep_value(pos,0)

    def evaluate(self, adc, ranges, override):
        for i,v in enumerate(ranges):
            self.dep_value(0x300+i*8,v)
            self.put(self.ranges+8*i,self.dep[0x300+i*8])
        self.put(self.obj+0x170,adc,4)
        self.reads, self.writes, self.overrides = [], {}, {}
        for i in range(4):
            pos = 0xe8+i*16
            self.dep_value(pos,5+i)
            if override & (1<<i):
                self.overrides[pos] = 5+i
        self.call(0x35cc10,self.obj,self.status)
        wanted = []
        # In single-core mode neither spare core belongs to an enabled
        # input. The expert uses the 1 V default for their offset keys.
        span = ranges[adc//2] if self.bank_mode==4 or adc%2==0 else 1.
        for field, key, pos in [(91,1.,0xe8), (92,.5,0x108), (90,span,0xf8)]:
            if pos not in self.overrides:
                wanted.append(dict(field=field, AdcChannel=adc, AdcMode=self.bank_mode, Range=key))
        assert self.reads == wanted
        result = []
        for i, v in enumerate([code(91,adc), code(90,adc), code(92,adc), 7]):
            pos = 0xe8+i*16
            actual = self.overrides.get(pos,v)
            for ptr in (pos, 0x130+16*i):
                assert self.writes[ptr] & 0xffffffff == actual
            result.append(actual)
        assert len(self.writes)==8
        return result


def expert(blob):
    model = Trim(blob)
    model.configure()
    cases = 0
    for mv in RANGES_MV:
        for adc in range(4):
            for override in range(16):
                model.evaluate(adc,(mv/1000, 1. if mv!=1000 else 2.),override)
                cases += 1
    print("Expert: gain, offset, phase and trimmer, including all override masks:",cases)
    return [model.evaluate(adc,(1.,1.),0) for adc in range(4)]

class Table(Controls):
    def resolved(self, u, addr, *args):
        node = u.reg_read(regid('r12'))
        field, adc = self.pending
        pos = cell(field,adc,self.bank_mode)
        assert self.get(node+0x340,4)==0 and self.get(node+0x258,4)==pos
        assert self.get(node+0x268,4)==87 and self.get(node+0x250,4)==1
        assert self.get(node+0x1d8,4)==self.previous.get(pos,0x200)
        self.previous[pos] = code(field,adc)
        self.put(node+0x1d8,self.previous[pos],4)
        self.pending = None

    def verify(self, mode=4):
        assert type(mode) is int and mode in (0,4,8,10)
        self.bank_mode = mode
        self.previous = {}
        self.hook(0x941aa,self.resolved)
        key,pair,val = self.allocate(0xb8),self.allocate(24),self.allocate(8)
        self.put(pair+8,pair+16)
        self.u.mem_write(pair+16,b"field\0")
        count = 0
        for adc in range(4):
            for field in (90,91,92):
                for mv in RANGES_MV:
                    self.put(pair,field,4)
                    self.call(0x16eee0,key,pair)
                    for setter,value in [(0x16d870,mode),(SET[0xb0],adc),(SET[0x58],bits(mv/1000))]:
                        self.put(val,value)
                        self.call(setter,key,val,self.status)
                    self.pending = field, adc
                    self.call(self.get(self.get(self.obj)+0x98),self.obj,key,self.status)
                    assert self.pending is None and self.u.reg_read(rax)==code(field,adc)
                    count += 1
        assert count==132 and len(self.previous)==12
        print(f"Runtime: verified 12 distinct mode-{mode} locations in",count,"lookups")


def serializer(rows, packed=None):
    q = Inputs()
    adc = q.m+0x710
    assert q.g(adc+8,4)==4 and q.g(adc+0xec,4)==1
    assert q.g(adc+0x30)-q.g(adc+0x28)==64
    desc,data = q.alloc(24),q.alloc(64)
    for i in range(3):
        q.p(desc+8*i,data+(64 if i else 0))
    # k11774 descriptor = phase, gain, offset, trimmer. The logical
    # order above is gain, offset, phase, trimmer. Check every bit
    # against the EV10AQ190A SPI map (rev 1070C, sections 6.6.10–20).
    reference=b''.join(struct.pack('<4I',phase,gain,offset,trimmer)
                       for gain,offset,phase,trimmer in rows)
    if packed is not None:
        assert packed==reference
    q.u.mem_write(data,reference if packed is None else packed)
    timers = []
    q.hook(12094,lambda: timers.append(tuple(q.arg(i) for i in (1,2,3))) or 0)
    ready = ('R',0x20e58,1)
    wanted = []
    def put(value):
        wanted.extend([ready,('W',0x20e5c,value),('W',0x20e54,0x02021710),ready])
    def read(answer):
        wanted.extend([ready,('W',0x20e5c,0x11),('W',0x20e54,0x02020f10),ready,
                       ready,('W',0x20e54,0x02031710),ready,('R',0x20e5c,answer)])
    answers = []
    for ch in range(4):
        put(0x8f0001+ch)
        put(0x930007)
        put(0xa20000+code(91,ch))
        put(0xa00000+code(90,ch))
        put(0xa40000+code(92,ch))
        put(0x9000a8)
        for answer in [1]*ch+[0,0]:
            answers.append(answer)
            read(answer)
        put(0x900000)
    seq = iter(answers)
    q.bus[0x20e5c] = lambda: next(seq)
    q.call(11774,adc,desc,q.status)
    assert next(seq,None) is None and timers == [(10000,3,1)]*4
    assert q.ops == wanted
    print('k11774: four unique ADC paths, busy and idle confirmation,',len(wanted),'bus accesses')


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python3 tools/trace_adc_trim.py NI_LINUX_DIRECTORY')
    root = Path(sys.argv[1])/'files/usr/lib/x86_64-linux-gnu'
    blob = (root/'libnihsdeu.so.26.8.0').read_bytes()
    rows = expert(blob)
    serializer(rows)
    v = Table((root/'libnihsdru.so.26.8.0').read_bytes())
    v.generate(Expert(blob).make(TOPAZ, True))
    v.verify()

