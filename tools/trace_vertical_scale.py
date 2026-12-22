"""NI integer scaling calculation on an isolated x86-64 CPU.

Exercises the actual Topaz accumulated scaling vtable, its standard branch,
and the runtime data type implementation. Dependencies and the ADC payload
are synthetic. This does not establish a physical voltage or channel map.
"""
from hashlib import sha256
from pathlib import Path
import sys

from trace_calibration import RUNTIME, READ_EXEC, rip
from trace_edge_levels import Builder, fp


class Scaling(Builder):
    runtime = 0x700000
    symbols = {
        'C1ERKS0_': 0x1760e0, 'D1Ev': 0x175db0, '15isFloatingPoint': 0x175ff0,
        '13getSizeInBits': 0x175fc0, '16getNumOfElements': 0x175e60,
    }

    def __init__(self, directory):
        root=Path(directory)/'files/usr/lib/x86_64-linux-gnu'
        super().__init__((root/'libnihsdeu.so.26.8.0').read_bytes())
        data=(root/'libnihsdru.so.26.8.0').read_bytes()
        assert sha256(data).hexdigest()==RUNTIME
        assert self.get(0x4a6310+0x60)==0x360560
        assert self.get(0x48f440+0x60)==0x25e250
        assert fp(self.get(0x39c948))==0.25
        self.u.mem_map(self.runtime,0x200000,READ_EXEC)
        self.u.mem_write(self.runtime,data[:0x200000])
        self.reloc={0x7bec0:0x175e60,0x7d1e0:0x175ee0,0x7d3c0:0x175de0}
        for addr in self.reloc:
            self.hook(self.runtime+addr,self.link)
        self.put(self.obj+0xd0,1,4)
        self.output=[self.allocate(8) for _ in range(4)]
        self.path=[]
        self.types={}
        for address in (0x360560,0x29e1a0,0x25e250):
            self.hook(address,self.enter)

    def enter(self,u,address,*_):
        self.path.append(address)

    def link(self,u,address,*_):
        u.reg_write(rip,self.runtime+self.reloc[address-self.runtime])

    def ext(self,u,addr,*args):
        name=self.proxies[addr]
        if '9tDataType' in name:
            target=next(v for k,v in self.symbols.items() if k in name)
            return u.reg_write(rip,self.runtime+target)
        super().ext(u,addr,*args)

    def proxy(self,u,addr,*args):
        if addr==0x600020 and self.arg(0) in self.types:
            return self.ret(self.types[self.arg(0)])
        if addr==0x600028 and self.getters[self.arg(0)]==0x140:
            return self.ret(self.arg(0)+8)
        super().proxy(u,addr,*args)

    def calculate(self,span,center,output=2,format_id=0,probe=1.,bits=10):
        for pos,x in [(0xe0,0),(0xe8,0),(0xf0,bits),(0xf8,span),(0x100,center),
                      (0x118,0),(0x120,probe),(0x140,format_id),(0x168,0)]:
            self.dep_value(pos,x)
        for pos,kind in [(0xe0,2),(0xe8,output)]:
            offset=self.dep[pos]
            if offset not in self.types:
                self.types[offset]=self.allocate(16)
            self.put(self.types[offset]+8,kind,4)
        self.path.clear()
        self.call(0x360560,self.obj,*self.output,self.status)
        assert self.path==[0x360560,0x29e1a0,0x25e250]
        return tuple(fp(self.get(x)) for x in self.output)


def verify(directory):
    b = Scaling(directory)
    count = 0
    for span in (0.0492,0.1011,0.1983,0.51,1.012,2.012,4.98,9.90,19.5,49.9):
        for center in (0.,0.03781,-0.00765):
            for probe in (1.,10.):
                expected = center*probe
                ordinary=b.calculate(span,center,2,0,probe)
                aligned=b.calculate(span,center,2,0x27e1,probe)
                assert ordinary==(span/1024,expected)*2 and aligned==(span/65536,expected)*2
                assert b.calculate(span,center,1,0,probe)==(span/256,expected)*2
                assert b.calculate(span,center,8,0,probe)==(span/1024,expected,1.,0.)
                for code in range(-512,512):
                    assert code*ordinary[0]+ordinary[1] == (code<<6)*aligned[0]+aligned[1]
                    count+=1
    return count


if __name__ == '__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit("usage: python3 tools/trace_vertical_scale.py NI_LINUX_DIRECTORY")
    print("NI-SCOPE standard path: integer, aligned integer and float,", verify(sys.argv[1]), "synthetic code comparisons")
