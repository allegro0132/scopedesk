"""Verify Tomic variable-capacitance table selection on synthetic NI objects.

Three independent paths execute the pinned Linux expert, EEPROM runtime
and input serializer in virtual memory. No PCI access, no real coefficients.
"""
from pathlib import Path
import sys
from trace_calibration import STACK
from trace_edge_levels import Builder, bits, fp, regid, rip
from trace_control_keys import Controls, Expert, TOPAZ, SET, rax
from trace_frontend import Inputs
from calibration_map import RANGES_MV


class CapBuilder(Builder):
    def __init__(self, blob):
        super().__init__(blob)
        assert fp(self.get(0x39b380)) == 50. and fp(self.get(0x3b6be0)) == 1.e6
        self.override = False

    def proxy(self, u, addr, *args):
        if addr == 0x600028:
            return self.ret(self.arg(0)+8)
        if addr == 0x600050:
            assert self.getters[self.arg(0)] == 0x138
            return self.ret(int(self.override))
        super().proxy(u, addr, *args)

    def ext(self, u, addr, *args):
        if 'createRangeIdentifier' in self.proxies[addr]:
            self.tags[self.arg(0)] = {'Range': fp(u.reg_read(regid('xmm0')) & ((1<<64)-1))}
            return self.ret(self.arg(0))
        super().ext(u, addr, *args)

    def read(self, caller, method):
        assert caller == 0x170 and method == 0x98
        tag = self.tags[self.arg(1)]
        self.reads.append(tag)
        self.ret(self.compensation)

    def evaluate(self, ch, mv, ohms, alternate, override, valid, count=2, *, word=0x715a):
        assert type(word) is int and 0<=word<=0xffff
        self.compensation=word
        self.writes, self.reads, self.tags = {}, [], {}
        self.override = override
        for pos, val in ((0x120, float(ohms)), (0x138, 0x4455), (0x158, 0),
                         (0x170, 0), (0x178, valid), (0x198, alternate)):
            self.dep_value(pos, int(val) if isinstance(val, bool) else val)
        self.put(self.params+0xc0, self.params+0x300)
        self.put(self.params+0xc8, self.params+0x300+8*count)
        sp = STACK-8
        for reg, val in [('rsp',sp),('rbp',self.obj),('rbx',self.status),
                         ('r15',sp+0x780),('r13',sp+0x600)]:
            self.u.reg_write(regid(reg), val)
        self.put(sp+0x10, sp+0x6c0)
        self.put(sp+0x28, sp+0x180)
        self.tags[sp+0x180] = {'Channel': ch}
        self.put(sp+0x40, self.get(0x39b380))
        self.put(sp+0x70, bits(mv/1000))
        self.u.emu_start(0x35d6c2, 0x35d7f8, count=180, timeout=100000)
        assert self.u.reg_read(rip) == 0x35d7f8 and not self.get(self.status+8, 4)
        values = {pos: val & 0xffffffff for pos, val in self.writes.items()}
        if count <= 1:
            assert not self.reads and not values
        elif override and valid:
            assert not self.reads and values == {0x158: 0x4455}
        else:
            expected = mv/1000 if ohms == 1_000_000 and not alternate else 50.
            assert self.reads == [{'field':7, 'Channel':ch, 'Range':expected}], self.reads
            assert values == {0x138:word, 0x158:word}, values


def verify_builder(blob):
    b = CapBuilder(blob)
    total = 0
    for ch in (0,1):
        for mv in RANGES_MV:
            for ohms in (50, 1_000_000):
                for alternate in (False, True):
                    for override in (False, True):
                        for valid in (False, True):
                            b.evaluate(ch, mv, ohms, alternate, override, valid)
                            total += 1
            b.evaluate(ch, mv, 1_000_000, False, False, False, 1)
            total += 1
    return total

class CapTable(Controls):
    def resolved(self, u, addr, *args):
        node = u.reg_read(regid("r12"))
        if self.get(node+0x340, 4):
            key = node+0x348
            assert self.get(node+0x340, 4) == 1 and self.get(node+0x258, 4) == 0
            assert not self.alias and self.get(key+8, 4) == 7
            assert self.get(key+0x38, 4) == self.channel
            assert fp(self.get(key+0x58)) == self.target
            self.alias = True
            return
        assert self.get(node+0x250, 4) == 1 and self.get(node+0x268, 4) == 85
        assert self.get(node+0x258, 4) == self.expected
        prior = self.visited.setdefault(self.expected, 0x7fff)
        assert self.get(node+0x1d8, 4) == prior, (self.channel,self.expected,prior,self.get(node+0x1d8, 4))
        self.visited[self.expected] = self.expected+0x7000
        self.put(node+0x1d8, self.expected+0x7000, 4)
        self.seen += 1

    def verify(self):
        self.hook(0x941aa, self.resolved)
        key, pair, val = self.allocate(0xb8), self.allocate(24), self.allocate(8)
        self.put(pair+8, pair+16)
        self.u.mem_write(pair+16, b"field\0")
        self.put(pair, 7, 4)
        self.visited = {}
        self.seen = aliases = 0
        for ch in range(4):
            for mv in RANGES_MV:
                bucket = int(mv >= 2000) + int(mv >= 20000)
                self.channel, self.target, self.alias = ch, (0.05, 2., 20.)[bucket], False
                self.expected = 692+4*(ch*3+bucket)
                self.call(0x16eee0, key, pair)
                self.put(val, ch, 4)
                self.call(SET[0x38], key, val, self.status)
                self.put(val, bits(mv/1000))
                self.call(SET[0x58], key, val, self.status)
                self.call(self.get(self.get(self.obj)+0x98), self.obj, key, self.status)
                assert self.alias == (mv/1000 != self.target)
                assert self.u.reg_read(rax) == self.expected+0x7000
                aliases += self.alias
        assert self.seen == 44 and aliases == 32 and len(self.visited) == 12
        return self.seen, aliases


def verify_serial():
    total = 0
    for ch in (0,1):
        q = Inputs()
        cfg = q.cfg+0x74*ch
        assert q.g(cfg+8,4) == 0 and q.g(cfg+0x20,4) == 0x8000
        base = 0x180000 + (ch<<16)
        bias, vcap = 0x8000, 0
        for offset, code, settle in ((0x8011,0x7263,40650), (0x8012,0x7263,30000),
                                     (0x8012,0x7342,10000), (0x8012,0,10000)):
            q.p(cfg+8, code, 4)
            ops = q.apply(ch, {0:17,0x10:0,0x14:1_000_000,0x18:18,0x1c:1,0x20:offset})
            wanted = []
            if offset != bias:
                wanted += [(0x20e5c,base+offset), (0x20e54,0x065a1701)]
            if code != vcap:
                wanted += [(0x20e5c,base+code), (0x20e54,0x060e1701)]
            wanted += [(0x20e60,4), (0x20e5c,0x031f56dc), (0x20e54,0x0f422410+(ch<<18)),
                       (0x20e5c,2<<(2*ch)), (0x20e54,0x025e0701)]
            assert [(b,c) for a,b,c in ops if a == 'W'] == wanted
            assert [(b,c) for a,b,c in ops if a == 'R'] == [(0x20e58,1)]*(len(wanted)-1)
            assert [op for op in ops if op[0] not in ('R','W')] == [('T',settle,2)]
            assert ops[-1] == ('T',settle,2)
            bias, vcap = offset, code
            total += 1
    return total

if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        sys.exit('usage: python3 tools/trace_vcap.py NI_LINUX_DIRECTORY')
    root = Path(sys.argv[1])/'files/usr/lib/x86_64-linux-gnu'
    blob = (root/'libnihsdeu.so.26.8.0').read_bytes()
    print("Builder decisions:", verify_builder(blob))
    model = CapTable((root/'libnihsdru.so.26.8.0').read_bytes())
    model.generate(Expert(blob).make(TOPAZ, True))
    print("NI VCAP keys and aliases:", model.verify())
    print("Serializer sequences:", verify_serial())

