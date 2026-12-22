"""Check the Topaz pipeline contribution through the NI-SCOPE 26.8 stack.

The virtual kernel implements its 0x2717 branch. Synchronization, RPC
transport, registry nodes and attribute providers are test doubles.
No NI services or hardware are contacted.
"""
from pathlib import Path
import struct
import subprocess
import sys

from trace_dma import VirtualScope,STUB
from trace_calibration import Machine,RUNTIME,STACK,READ_EXEC,regid,rsp
from trace_analog_delay import Timing
from trace_frontend import TOPAZ


def kernel():
    class Bus(VirtualScope):
        def read(self):
            raise AssertionError('unexpected PCI read')
        def write(self):
            raise AssertionError('unexpected PCI write')
    q=Bus()
    board=q.alloc(0x1000)
    output=q.alloc(0x200)
    table=q.alloc(0x200)+0x60
    q.p(board,table)
    q.p(board+0x540,1,4)
    q.p(output+8,output+0x80)
    q.p(table+0x80,STUB+0x8100)
    q.p(output+0xc0,STUB+0x8110)
    decoded=[]
    def write():
        assert q.arg(0)==output+8 and q.arg(2)==q.status+8
        decoded.append(q.arg(1)&0xffffffff)
    # Mock the driver lock, state check and output block.
    for n in (11321,11325):
        q.hook(n,lambda:0)
    q.handlers[STUB+0x8100]=lambda:0
    q.handlers[STUB+0x8110]=write
    q.call(1141,board,0x2717,0,output,q.status)
    assert decoded==[0,0] and q.ops==[]
    return decoded


class Client(Machine):
    def __init__(self,blob):
        super().__init__(blob,RUNTIME)
        self.u.mem_map(0,0x210000,READ_EXEC)
        self.u.mem_write(0,blob[:0x210000])
        self.u.mem_map(0x600000,4096,READ_EXEC)
        self.put(self.obj,0x1d8f60)
        assert self.get(self.get(self.obj)+0x150)==0x83370
        self.proxy=self.allocate(32)
        self.put(self.obj+8,self.proxy)
        self.put(self.proxy,self.proxy)
        self.put(self.proxy+0x18,0x600000)
        self.results=self.allocate(8)
        self.hook(0x600000,self.request)
        for addr in (0x7b8e0,0x7b5a0,0x7c840):
            self.hook(addr,self.stream)

    def request(self,u,addr,*_):
        assert (self.arg(0),self.arg(1),self.arg(2),self.arg(3),self.arg(4))==(
            self.proxy,0x2717,0,self.parameter,self.status)
        self.calls+=1
        self.ret()

    def stream(self,u,addr,*_):
        if addr==0x7b8e0:
            self.parameter=self.arg(0)
            assert self.arg(1)==8 and self.arg(2)==self.status
        else:
            assert self.arg(0)==self.parameter
            if addr==0x7c840:
                assert self.calls==1 and self.arg(1)==self.status+8
                return self.ret(next(self.values))
        self.ret()

    def decode(self,words):
        self.calls=0
        self.values=iter(words)
        self.put(self.results,0xabcdefab01234567)
        self.call(0x83370,self.obj,self.results,self.results+4,self.status)
        assert self.calls==1 and next(self.values,None) is None
        return [self.get(self.results+i,4) for i in (0,4)]


class Pipeline(Timing):
    def __init__(self,blob):
        super().__init__(blob)
        self.parent=self.allocate(0x2b000)
        self.root=self.parent+0x20368
        self.graph=self.parent+0x4bc0
        assert self.get(0x4a5c90+0x48)==0x356800
        self.put(self.root,0x4a5c90)
        self.put(self.root+0x160,self.allocate(0x5000))
        self.put(self.parent+0x50,self.allocate(64))
        self.client=self.allocate(0x180)
        self.put(self.parent+0x4ba8,self.client)
        self.put(self.client,self.client)
        self.u.mem_map(0x610000,4096,READ_EXEC)
        self.hook(0x610000,self.ask)
        self.hook(0x610008,self.register)
        self.put(self.client+0x150,0x610000)
        self.device=self.allocate(128)
        self.put(self.device+0x18,TOPAZ,4)
        for pos in (0x2c60,0x9230,0x9330,0x9130,0x16720,0x176e0,0x173b8,0x17088,
                    0x16178,0x16bd0,0x18ec0,0x18548,0x195d8,0x19120,0x172e8,0x19f90):
            p=self.allocate(0x28)
            self.put(p+0x10,0x610008)
            self.put(p+0x18,0x610008)
            self.put(p+0x20,0x610008)
            self.put(self.graph+pos,p)
        for addr in (0x246120,0x2461d0,0x349a80,0x33f8d0,0x1b2ee0,0x1b3090):
            self.hook(addr,lambda *_:self.ret())
        # The Tomic branch reuses this table after initializing its
        # per-model defaults. String and vector helpers are mocked.
        self.put(self.graph+0x1ade8,0xaaaaaaaaaaaaaaaa)
        self.reg(r12=self.device,r15=self.graph,rbp=self.status,rbx=STACK-80,rsp=STACK-128)
        self.run(0x340d12,0x340eed)
        assert self.get(self.graph+0x1ade8)==1<<32
        self.params=self.graph+0x1a7f0

    def reg(self,**regs):
        for name,v in regs.items():
            self.u.reg_write(regid(name),v)

    def ask(self,*_):
        a=self.parent+0xb40
        assert [self.arg(i) for i in range(4)]==[self.client,a,a+4,self.status]
        for j,v in enumerate(self.pair):
            self.put(a+4*j,v,4)
        self.ret()

    def register(self,*_):
        assert self.arg(1)==self.root+0x8638 and self.arg(2)==self.status
        self.dependencies.append(self.arg(0)-self.graph)
        self.ret(self.arg(0))

    def bind(self,pair):
        self.pair=pair
        self.dependencies=[]
        self.put(self.parent+0xb40,0xcafef00dbeefbabe)
        self.reg(rsp=STACK-0x100,rbp=self.parent,rbx=self.status)
        self.run(0x1ccceb,0x1ccd1d)
        self.reg(rsp=STACK-0x100,rbp=self.parent,rbx=self.status)
        self.run(0x344ce4,0x22566c)
        # Skip registration of the unrelated controllers.
        self.run(0x2257cd,0x273c69)
        cfg=self.root+0x8638
        assert self.dependencies[-4:]==[0x195d8,0x19120,0x172e8,0x19f90]
        assert [self.get(cfg+i,4) for i in (0x170,0x174)]==pair
        self.obj=cfg
        self.put(cfg,0x4a7400)
        self.put(cfg+0xd0,1,4)
        self.put(cfg+0xd8,self.params)


def check(root,cpp=False):
    oracle=[]
    rows=[]
    files=root/'files/usr/lib/x86_64-linux-gnu'
    blob=(files/'libnihsdeu.so.26.8.0').read_bytes()
    runtime=Client((files/'libnihsdru.so.26.8.0').read_bytes())
    actual=kernel()
    # Distinguishable nonzero test replies verify order and signed
    # conversion independently of Topaz's two identical return words.
    pairs=[(actual,(0,0)),([248,14],(-8,14)),([14,248],(14,-8)),([128,127],(-128,127))]
    checked=0
    for payload,expected in pairs:
        unit=Pipeline(blob)
        decoded=runtime.decode(payload)
        assert decoded==[v&0xffffffff for v in expected]
        unit.bind(decoded)
        for ch in (0,1):
            for edge in (10171,10280):
                for mode in (0x2773,0x2777):
                    for divisor in (1,500,1250,2500,5000,6250,12500):
                        for delay in (-.801e-6,-15.6e-9,-1e-12,0.,1e-12,15.6e-9,.801e-6):
                            unit.full(ch,edge,delay,mode,2.5e9,divisor,expected[0],bound=True)
                            checked+=1
                            if cpp and payload is actual:
                                rising=int(unit.reads[0]['Edge']==10280)
                                raw=struct.pack('<f',delay)[::-1].hex()
                                rows.append(f'{ch} {rising} {divisor} {raw}\n')
                                def signed(k):
                                    negative,n=unit.writes[k]
                                    return -n if negative else n
                                oracle.append(f'{raw} {signed(0x168)} {signed(0x178)}')
        assert unit.get(unit.obj+0x174,4)==decoded[1]
    if cpp:
        exe=Path(__file__).resolve().parents[1]/'build/tests/tomic_timing'
        lines=subprocess.run([str(exe),'--oracle'],input=''.join(rows),text=True,
                             stdout=subprocess.PIPE,check=True).stdout.splitlines()
        assert len(oracle)==len(lines)==392
        for i,(observed,target) in enumerate(zip(lines,oracle)):
            assert observed==target,(i,rows[i],observed,target)
        print('Local field 1 conversion:',len(lines),'comparisons with the NI expert passed')
    print('Topaz pipeline: 2 kernel words, 4 response pairs and',checked,'timing cases verified')


if __name__=='__main__':
    if not __debug__ or not (len(sys.argv)==2 or (len(sys.argv)==3 and sys.argv[2]=='--check-cpp')):
        sys.exit('usage: python3 tools/trace_topaz_pipeline.py NI_LINUX_DIRECTORY [--check-cpp]')
    check(Path(sys.argv[1]),len(sys.argv)==3)

