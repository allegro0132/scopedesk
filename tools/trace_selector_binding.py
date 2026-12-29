"""Exercise the pinned NI 26.8 Tomic calibration selector in memory.

Both input names and channel values are synthetic. The output number is
an internal selector and does not identify a physical signal.
"""
from pathlib import Path
import sys
from trace_edge_levels import Builder
from trace_calibration import STACK,regid,rsp


class Selector(Builder):
    def __init__(self,blob):
        super().__init__(blob)
        for where in (0x18,0x40):
            base=self.allocate(256)
            for i,value in enumerate((base,base,0,base+256)):
                self.put(self.params+where+i*8,value)
        self.u.reg_write(rsp,STACK-0x80)
        for k,v in dict(r15=self.params-0x1a7f0,rbp=self.status,rbx=STACK-0x50).items():
            self.u.reg_write(regid(k),v)
        self.run(0x34078b,0x340a71,10000)
        def vector(where):
            a,b=[self.get(self.params+where+i) for i in (0,8)]
            assert b-a==36 and self.get(self.params+where+0x10,1)==0
            return [self.get(p,4) for p in range(a,b,4)]
        self.rows=list(zip(vector(0x18),vector(0x40)))
        assert self.rows==[(10230,10),(10473,2),(10050,2),(10472,1),(2,7),
                           (4,8),(105,20),(106,21),(10475,0)]
        self.graph=self.allocate(0x1c000)
        self.device=self.allocate(0x9000)
        self.ctrl=self.device+0x6908
        self.settings=self.allocate(0x500)
        self.key=self.graph+0xe478
        self.out=self.graph+0x160b0
        self.inputs=[self.allocate(0x900) for _ in range(2)]
        self.channels=[p+0x618 for p in self.inputs]
        self.vec=self.allocate(16)
        self.put(self.graph+0x30,self.vec)
        self.put(self.graph+0x38,self.vec+16)
        for j,p in enumerate(self.inputs):
            self.put(self.vec+j*8,p)
        for p in [self.out]+self.channels:
            self.put(p,self.access)
        for a in (0x37f440,0x37f450,0x37f2e0):
            self.hook(a,self.allocated)
        self.hook(0x2461d0,self.start)
        self.hook(0x268b70,lambda *_:self.ret())
        self.hook(0x35ecb0,lambda *_:self.ret())
        self.u.reg_write(regid('r14'),self.graph)
        self.u.reg_write(regid('r12'),self.status)
        # Construct the enum access object, its property ID and defaults.
        # Only dependency registration is stubbed. The actual factory and
        # getter now decide which of the three candidate words is used.
        self.run(0x19e9ef,0x19ea39)
        assert self.get(self.key)==0x468968
        assert self.get(0x468978)==0x16ec00
        self.run(0x1bfce2,0x1bfd30)
        assert self.get(self.graph+0xe390,4)==0x1969
        self.hook(0x285d50,self.register)
        self.hook(0x2862a0,self.register)
        self.hook(0x15ba00,self.attribute)
        assert [self.get(self.graph+i,4) for i in (0xe3b8,0xe3bc,0xe3c0)]==[10230]*3
        # Start at the Tomic binding and stop after the common source builder.
        self.u.reg_write(rsp,STACK)
        self.put(STACK+8,0)
        self.put(STACK+16,self.status)
        for k,v in zip(('rdi','rsi','rdx','rcx','r8','r9'),
                       (self.device,self.obj,self.graph,0,self.settings,0)):
            self.u.reg_write(regid(k),v)
        self.run(0x356cf0,0x356d1f,10000)
        assert self.get(self.ctrl+0xe0)==self.settings+0x14
        assert self.get(self.ctrl+0xe8)==self.out
        self.getter=self.get(self.ctrl+0xf0)
        assert self.get(self.getter)==0x456e60
        assert self.get(self.getter+16)==self.graph+0xe388
        assert self.get(0x456e88)==0x15ba10
        self.call(0x15ba10,self.getter,self.status)
        assert self.u.reg_read(regid('rax'))==self.graph+0xe3bc
        a=self.get(self.ctrl+0xf8)
        assert self.get(self.ctrl+0x100)==a+16 and [self.get(a+i*8) for i in range(2)]==self.channels
        assert self.get(0x48e718+0x68)==0x25b660

    def register(self,u,addr,*_):
        expected=(self.graph+0xe3e8,self.ctrl)
        if addr==0x2862a0:
            expected=expected[::-1]
        assert (self.arg(0),self.arg(1))==expected and self.arg(2)==self.status
        self.ret()

    def attribute(self,*_):
        # Only used for error reporting. Dynamic symbol in the Linux ELF.
        assert self.arg(0)==self.getter
        self.ret(self.get(self.graph+0xe390,4))

    def start(self,*_):
        assert self.arg(0)==self.ctrl and self.arg(1)==self.obj and self.arg(2)==self.status
        self.put(self.ctrl,0x48e718+16)
        self.put(self.ctrl+0xd8,self.params)
        self.put(self.ctrl+0xd0,1,4)
        self.ret()

    def ext(self,u,addr,*args):
        if self.proxies[addr] in ('memmove','memcpy'):
            return self.copy(u,addr)
        return super().ext(u,addr,*args)

    def proxy(self,u,addr,*_):
        p=self.arg(0)
        method=addr-0x600000
        if self.arg(1)==self.ctrl:
            assert self.arg(2)==self.status
            assert (p==self.out and method==0x18 or
                    p in self.channels and method==0x10)
            return self.ret(p)
        if p in self.channels and method==0x20:
            assert self.arg(1)==self.status
            return self.ret(p+8)
        if p==self.out and method==0x20:
            assert self.arg(2)==self.status
            self.changes.append(self.get(self.arg(1),4))
            return self.ret()
        raise ValueError(p,method)

    def select(self,request,channels):
        self.changes=[]
        if request is not None:
            self.put(self.graph+0xe3bc,request,4)
        for p,v in zip(self.channels,channels):
            self.put(p+8,v,4)
        sentinel=b'\x9d'*0x500
        self.u.mem_write(self.settings,sentinel)
        self.call(self.get(self.get(self.ctrl)+0x58),self.ctrl,self.status)
        actual=self.get(self.settings+0x14,4)
        assert self.changes==[actual]
        assert bytes(self.u.mem_read(self.settings,0x500))==sentinel[:20]+actual.to_bytes(4,'little')+sentinel[24:]
        return actual

def test(folder):
    q=Selector((folder/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes())
    assert q.select(None,(10050,10050))==10
    for first in (10050,10045):
        for second in (10050,10045):
            for request,code in q.rows:
                assert q.select(request,(first,second))==code
    for i in (0,1,2):
        assert q.select(10230,(10066 if i!=1 else 10050,10066 if i!=0 else 10045))==2
    print('NI source selector: initial, 36 explicit input pairs and 3 override cases passed')


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python3 tools/trace_selector_binding.py NI_LINUX_DIRECTORY')
    test(Path(sys.argv[1]))

