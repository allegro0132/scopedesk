"""Trace the PXIe-5160 ADC output bindings in NI-SCOPE 26.8.

Use the original descriptor-vector construction loop, node constructors,
builder associations, builder, and store instructions in the expert.
Use synthetic values and a virtual CPU. Only dependency notifications,
host memory services and external attributes are supplied by this test.
No host-user to kernel operating-system transport or device access.
"""
import json
from pathlib import Path
import struct
import sys

from trace_adc_trim import Trim, RANGES_MV, serializer
from trace_calibration import STACK, rip, rsp, regid
from trace_frontend_commit import verify


class Linked(Trim):
    def prepare(self):
        self.configure()
        self.hook(0x37f2e0,self.allocated)
        # Skip four subscription callbacks after NI creates each accessor.
        # Keep the original references and the real setter at 0x1e63b0.
        self.hook(0x2061bd,lambda u,*_: u.reg_write(rip,0x2061fd))
        self.hook(0x1e63b0,self.collect)
        self.base=self.allocate(4*0x328)
        self.storage_root=self.allocate(0x7da0)
        self.out=self.allocate(64)
        self.issued={}
        self.hook(0x37f310,lambda *_:self.ret())
        self.assembled=self.allocate(0x700)
        # Reserve exactly four nodes and leave both vectors in private RAM.
        # 0x2d6005 reads settings+0x4f0, 0x2d617b calls 0x2cf180 followed
        # by 0x2cf360 to construct each node in the preallocated vector.
        for j in range(3):
            self.put(self.assembled+0x4f0+8*j,self.out+(64 if j else 0))
            self.put(self.storage_root+0x7338+8*j,self.base+(0x328*4 if j==2 else 0))
        for r,v in [('rbx',self.storage_root),('r13',self.assembled),('rsp',STACK-8)]:
            self.u.reg_write(regid(r),v)
        self.put(STACK+8,STACK-8+0x80)
        self.run(0x2d6005,0x2d63a0,500000)
        assert self.get(self.storage_root+0x7340)==self.base+0x328*4


    def ext(self,u,addr,*args):
        if self.proxies[addr]=='strlen':
            assert self.get(self.arg(0),1)==0
            return self.ret(0)
        super().ext(u,addr,*args)

    def collect(self,u,*_):
        w=self.issued[self.arg(0)]
        self.writes[w]=self.get(self.arg(1),4)

    def attach(self,i):
        assert self.get(self.base+i*0x328)==self.out+i*16
        for reg,v in [('rbx',self.status),('rdx',self.status),('rsi',self.obj),('r13',self.storage_root),('r15',self.obj),('r14d',i),('r12',i)]:
            self.u.reg_write(regid(reg),v)
        self.u.reg_write(rsp,STACK-8)
        # Preserve the IMUL from the builder, omit unrelated input links
        # and run the four output bindings and the ADC index store.
        self.run(0x35e688,0x35e68f,12)
        self.run(0x35e6cb,0x35e771,3000)
        assert self.get(self.obj+0x170,4)==i
        for j,pos in enumerate((0x150,0x130,0x140,0x160)):
            dst=self.get(self.obj+pos)
            self.issued[dst]=pos
            assert self.get(dst)==0x47af50
            assert self.get(self.get(dst+0x10)+8)==self.out+i*16+j*4


def check(blob):
    q=Linked(blob)
    q.prepare()
    total=0
    for i in range(4):
        q.attach(i)
        for span in RANGES_MV:
            for mask in range(16):
                # Sentinels prevent a stale or misdirected store from passing.
                full=bytes(q.u.mem_read(q.out,64))
                q.u.mem_write(q.out+16*i,b'\xcd'*16)
                gain,offset,phase,trim=q.evaluate(i,(span/1000,1.),mask)
                result=bytes(q.u.mem_read(q.out,64))
                expected=struct.pack('<4I',phase,gain,offset,trim)
                assert result==full[:16*i]+expected+full[16*(i+1):]
                total+=1
    assert total==704
    rows=[]
    for i in range(4):
        # Restore the already bound accessors for this converter.
        for address,pos in q.issued.items():
            field=q.get(q.get(address+0x10)+8)
            if q.out+16*i<=field<q.out+16*(i+1):
                q.put(q.obj+pos,address)
        rows.append(q.evaluate(i,(1.,1.),0))
    return rows,bytes(q.u.mem_read(q.out,64))


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python tools/trace_adc_binding.py NI_LINUX_DIRECTORY')
    directory=Path(sys.argv[1])
    rows,packed=check((directory/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes())
    # Feed the resulting bytes, unpermuted, into both kernel paths.
    serializer(rows,packed)
    catalog=Path(__file__).resolve().parents[1]/'tests/tomic-frontend.json'
    inputs=[r for r in json.loads(catalog.read_bytes())['rows'] if r[0]==1000000 and r[1]==1 and r[3:5]==[0,0]]
    assert len(inputs)==1
    n=sum(verify(directory,inputs*2,ch,bool(ch==0),packed) for ch in range(2))
    print('Tomic expert descriptor: 704 independent stores, actual 64-byte vector,',n,'paired kernel checks')

