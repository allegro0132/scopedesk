"""NI-SCOPE analog trigger time lookup, quantizers and TDC bounds.

Virtual data only. Attribute dependencies, the parsing of a channel name,
and the no-routing-override case are mocked. The public timing conversion
must not assume any sample clock, pipeline count or calibrated skew here.
"""
from pathlib import Path
import math
import struct
import sys

from trace_edge_levels import Builder, bits, fp, regid
from trace_control_keys import Controls, Expert, TOPAZ, rax


def f32(x):
    return struct.unpack('<f',struct.pack('<f',x))[0]


class Timing(Builder):
    def __init__(self, blob):
        super().__init__(blob)
        self.put(self.obj+0xd0,1,4)
        self.put(self.obj,0x4a7400)
        assert [self.get(0x4a7400+x) for x in (0x58,0x60,0x70,0x78)] == [
            0x272ab0, 0x2917b0, 0x292210, 0x3701d0]
        for addr in (0x19bd80,0x2f6290,0x2f64b0,0x37f450):
            self.hook(addr,self.mock)
        # Parameters are injected. Test positive, negative and zero cases.
        self.put(self.params+0x5f8,0,4)

    def mock(self,u,addr,*args):
        if addr==0x19bd80:
            self.u.mem_write(self.arg(0),bytes(32))
            return self.ret(self.arg(0))
        if addr==0x2f6290:
            return self.ret(self.channel)
        self.ret(0)

    def ext(self,u,addr,*args):
        name=self.proxies[addr]
        if 'tEEPromIDC1Ev' in name:
            self.channel_key=self.arg(0)
            return self.ret(self.arg(0))
        if 'createChannelIdentifier' in name:
            # At 0x3700ec the expert copies the complete key by value.
            # Mirror this in the tag dictionary used by the PLT hooks.
            assert self.arg(3)==0 and self.arg(1)==self.channel
            self.tags[self.channel_key]={'Channel':self.channel}
        return super().ext(u,addr,*args)

    def read(self, caller, method):
        tag=self.tags[self.arg(1)]
        self.reads.append(tag)
        if caller==0x138:
            assert method==0x98
            return self.ret(self.time[tag['field']])
        assert caller==0x1e0 and method==0xd0
        self.u.reg_write(regid('xmm0'),struct.unpack('<I',struct.pack('<f',self.value))[0])
        return self.ret()

    def tdc(self, mode, lo, hi):
        self.time={35:hi,36:lo}
        self.writes,self.reads={},[]
        for pos in (0xe0,0xe8,0xf0,0xf8,0x110,0x118,0x120,0x128,0x130,0x138):
            self.dep_value(pos,0)
        self.dep_value(0x100,mode)
        self.call(0x360750,self.obj,self.status)
        assert self.reads==[{'field':36},{'field':35}]
        enable=int(mode in (0x2773,0x2777))
        assert {k:v & 0xffffffff for k,v in self.writes.items()} == {
            0xf0:lo,0xf8:hi,0x118:lo,0x120:hi,0xe0:enable,0xe8:enable,0x110:enable,0x128:enable}

    def proxy(self,u,addr,*args):
        caller=self.getters[self.arg(0)]
        method=addr-0x600000
        if caller in (0x168,0x178) and method==0x20 and self.arg(2)==self.status:
            self.writes[caller]=(self.get(self.arg(1),4),self.get(self.arg(1)+8))
            return self.ret()
        if method in (0x28,0x30,0x48):
            return self.ret(self.arg(0)+8)
        return super().proxy(u,addr,*args)

    def full(self,ch,pol,v,mode,rate,div,delay,*,bound=False):
        self.channel,self.value=ch,v
        self.writes,self.reads={},[]
        for k,x in [(0xe8,mode),(0x188,pol),(0x1c0,0),(0x1e0,0),(0x150,0),(0x158,0),
                    (0x1c8,0),(0x120,rate),(0x128,div/rate),(0x160,rate/8),(0x168,0),
                    (0x178,0),(0x180,0),(0x140,1),(0x108,16),(0xf8,0),(0x100,4096)]:
            self.dep_value(k,x)
        if bound:
            assert self.get(self.obj+0x170,4)==(delay&0xffffffff)
        else:
            self.put(self.obj+0x170,delay & 0xffffffff,4)
        self.call(0x272ab0,self.obj,self.status)
        expected=10280 if mode==0x2777 else pol
        assert self.reads==[dict(field=1,Channel=ch,Edge=expected)]
        seconds=f32(v)+delay/rate
        clocks=math.ceil(abs(seconds*(rate/8)))
        samples=math.floor(abs(seconds/(div/rate))+.5)
        assert self.writes[0x168]==(int(seconds<0 and clocks>0),clocks)
        assert self.writes[0x178]==(int(seconds<0 and samples>0),samples)
        assert (self.writes[0x180] & 0xffffffff)==1


class TimeCells(Controls):
    def resolved(self,u,addr,*args):
        node=u.reg_read(regid('r12'))
        position,initial=self.pending
        assert self.get(node+0x340,4)==0 and self.get(node+0x258,4)==position
        assert self.get(node+0x1d8,4)==initial and self.get(node+0x250,4)==1
        assert self.get(node+0x268,4)==87
        self.put(node+0x1d8,position,4)
        self.pending=None

    def verify(self):
        self.hook(0x941aa,self.resolved)
        key,pair=self.allocate(0xb8),self.allocate(24)
        self.put(pair+8,pair+16)
        self.u.mem_write(pair+16,b"field\0")
        for field,pos,initial in ((35,8040,180),(36,8044,80),(29,17976,0),(30,17980,0)):
            self.put(pair,field,4)
            self.call(0x16eee0,key,pair)
            self.pending=pos,initial
            self.call(self.get(self.get(self.obj)+0x98),self.obj,key,self.status)
            assert self.pending is None and self.u.reg_read(rax)==pos


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python3 tools/trace_analog_delay.py NI_LINUX_DIRECTORY')
    root=Path(sys.argv[1])/'files/usr/lib/x86_64-linux-gnu'
    blob=(root/'libnihsdeu.so.26.8.0').read_bytes()
    timing=Timing(blob)
    for mode in (0x2773,0x2777,0x27f6,0x2834,0x28a1):
        for lo,hi in ((80,180),(43,214),(44,45)):
            timing.tdc(mode,lo,hi)
    n=0
    for ch in (0,1):
        for pol in (10171,10280):
            for mode in (0x2773,0x2777):
                for delay in (0,14,-8):
                    for div in (1,500,1250,2500,5000,6250,12500):
                        for v in (-0.801e-6,-15.6e-9,-1e-12,0.,1e-12,15.6e-9,0.801e-6):
                            timing.full(ch,pol,v,mode,2500000000.,div,delay)
                            n+=1
    print("Timing expert: 15 TDC selections and",n,"edge delay/quantization checks")
    lookups=TimeCells((root/'libnihsdru.so.26.8.0').read_bytes())
    lookups.generate(Expert(blob).make(TOPAZ,True))
    lookups.verify()
    print("Runtime: TDC and immediate timing keys verified")

