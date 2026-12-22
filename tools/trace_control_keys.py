"""Verify 5160 offset slope and two-comparator keys in NI's pinned runtime.

All reads and writes live on an emulated CPU. Each reverse lookup replaces
one simulated value with a unique sentinel, independently of card data.
"""
from pathlib import Path
import struct
import sys
from trace_calibration import Expert, Runtime, TOPAZ, regid, rax
from calibration_map import control_keys as keys

# tEEPromID value offset and setter.
SET = {0x38:0x16d710, 0x40:0x16d6f0, 0x58:0x16d730, 0x68:0x16d7b0,
       0x70:0x16d750, 0x78:0x16d770, 0xb0:0x16d890}


class Controls(Runtime):
    def __init__(self, blob):
        super().__init__(blob)
        self.observed = {}

    def typed(self,u,addr,*args):
        super().typed(u,addr,*args)
        key,offset,desc=(self.arg(i) for i in range(1,4))
        f=self.get(key+8,4)
        if f not in (1,7,10,114):
            return
        assert offset not in self.observed
        size,width,tag=struct.unpack('<III',u.mem_read(desc+0x70,12))
        assert size==width==4
        dims={}
        for pos in (0x20,0x28,0x38,0x40,0x50,0x58,0x68,0x70,0x78,0x80,0x88,0x98,0xa0,0xa8,0xb0):
            fmt='<d' if pos in (0x28,0x40,0x58,0x88) else '<I'
            n=struct.calcsize(fmt)
            if self.get(key+pos+n,1):
                dims[pos],=struct.unpack(fmt,u.mem_read(key+pos,n))
        self.observed[offset]=(f,offset,tag,dims)

    def resolved(self,u,addr,*args):
        node=u.reg_read(regid("r12"))
        field,offset,tag,_=self.pending
        assert not self.get(node+0x340,4)
        assert self.get(node+0x258,4)==offset
        assert self.get(node+0x268,4)==(85 if field in (7,114) else 87)
        assert self.get(node+0x250,4)==tag
        default=self.get(node+0x1d8,4)
        if tag==7:
            default,=struct.unpack('<f',struct.pack('<I',default))
        self.defaults.setdefault((field,tag),set()).add(default)
        self.put(node+0x1d8,self.sentinel,4)
        self.pending=None

    def verify_controls(self):
        expected=list(keys())
        assert len(self.observed)==len(expected)==128
        assert sorted(self.observed.values())==sorted(expected)
        self.hook(0x941aa,self.resolved)
        self.defaults={}
        key,pair,val=self.allocate(0xb8),self.allocate(24),self.allocate(8)
        self.put(pair+8,pair+16)
        self.u.mem_write(pair+16,b"field\0")
        for e in reversed(expected):
            f,offset,tag,dims=e
            self.put(pair,f,4)
            self.call(0x16eee0,key,pair)
            for pos,v in dims.items():
                self.u.mem_write(val,struct.pack('<d' if isinstance(v,float) else '<I',v))
                self.call(SET[pos],key,val,self.status)
            self.sentinel=(0x3f800000 if tag==7 else 0x20000000)+offset
            self.pending=e
            fn=self.get(self.get(self.obj)+(0xd0 if tag==7 else 0x98))
            self.call(fn,self.obj,key,self.status)
            result=self.u.reg_read(regid("xmm0") if tag==7 else rax)
            assert self.pending is None and (result&0xffffffff)==self.sentinel
        print("Verified 128 control keys, reverse lookups and typed reads. Virtual defaults:",self.defaults)


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python3 tools/trace_control_keys.py NI_LINUX_DIRECTORY')
    root=Path(sys.argv[1])/'files/usr/lib/x86_64-linux-gnu'
    spec=Expert((root/'libnihsdeu.so.26.8.0').read_bytes()).make(TOPAZ, True)
    model=Controls((root/'libnihsdru.so.26.8.0').read_bytes())
    model.generate(spec)
    model.verify_controls()
