"""Run NI-SCOPE 26.8 input controllers on a synthetic Tomic graph.

Construct the common and Tomic-specific output bindings in the pinned expert.
Replace registration, value providers and allocator only. All code executes
in x86 virtual memory. No NI services, PCI access or digitizer data.
"""
from pathlib import Path
import struct
import sys
from trace_edge_levels import Builder, bits, fp
from trace_frontend import attributes, TOPAZ, VECTORS
from trace_calibration import STACK, regid, rsp

# Request, result and device-side offsets in the four per-channel objects.
ROWS = (
    (0x5c18, 0x130, 0x48cff0, 0x24d240, 0x120, 0x1c),
    (0x5c78, 0x120, 0x48d1b0, 0x24b020, 0x110, 0x14),
    (0x81a0, 0x128, 0x4a7480, 0x374510, 0x108, 0x10),
    (0x8180, 0x140, 0x4a72a0, 0x372440, 0x120, 0x18),
)


class Inputs(Builder):
    def __init__(self,blob,count=2):
        assert count in (2,3)
        self.count=count
        super().__init__(blob)
        scalars={}
        table=attributes(blob,TOPAZ,scalars=scalars)
        for offset,name,fmt in VECTORS:
            raw=struct.pack('<'+fmt*len(table[name]),*table[name])
            ptr=self.allocate(len(raw))
            self.u.mem_write(ptr,raw)
            for j in range(4):
                self.put(self.params+offset-0x1a7f0+j*8,[ptr,ptr+len(raw),0,ptr+len(raw)][j])
        assert scalars=={0x1d8:500e6,0x1e8:300e6,0x1f8:500e6}
        for pos,hz in scalars.items():
            self.put(self.params+pos,bits(hz))
        self.put(self.params+0x300,count,4)
        self.root=self.allocate(0x9900)
        self.settings=self.allocate(0x510)
        self.outputs=self.allocate(0x310)
        self.device=self.allocate(0x1b000)
        self.base=self.allocate(self.count*0x74)
        self.input=self.allocate(count*0x4c00)
        self.actual=self.allocate(count*0x58)
        self.put(self.settings+0x4d0,self.base)
        self.put(self.outputs+0x2e8,self.actual)
        self.put(self.device+0x30,self.allocate(count*8))
        self.put(self.obj+0x18,self.params)
        self.links={}
        self.addresses={}
        for addr in (0x37f440,0x37f450):
            self.hook(addr,self.allocated)
        self.hook(0x2461d0,self.start)
        # A sibling builder consumes the input name. It has no primitive
        # output in this vector. Supply its destination to preserve strides.
        self.hook(0x247a50,lambda *_:self.ret())
        self.put(self.root+0x5c38,self.allocate(count*0x128))
        for offset,stride,vt,entry,_,_ in ROWS:
            assert self.get(vt+0x68)==entry
            addr=self.allocate(stride*count)
            self.put(self.root+offset,addr)
            for i in range(count):
                self.put(addr+stride*i,vt+0x10)
                self.addresses[offset,i]=addr+stride*i
        for i in range(count):
            base=self.input+i*0x4c00
            self.put(self.get(self.device+0x30)+8*i,base)
            for k in (0x12c8,0xbc8,0x720,0x43d8,0x618,0x4b10,0x828,0x44a8,0x2648):
                self.add(base+k,(i,k))
        for k in (0x2c60,0x3940,0x3db8,0x4dd0,0x3598):
            self.add(self.device+k,(count,k))
        # Slot 2 on the two-input product has a separate impedance source.
        # Reserve the range builder's graph even when tracing just the four
        # input fields. The range computation runs in trace_trig_connector.
        if self.count==3:
            self.special=self.root+0x8f98
            self.addresses[0x8f98,2]=self.special
            self.put(self.special,0x4a7320)
            assert self.get(0x4a7320+0x58)==0x36d990
            cfg=self.allocate(0x7000)
            output=self.allocate(0x4200)
            self.put(self.root+0x160,cfg)
            self.put(self.root+0x168,output)
            self.put(cfg+0x6698,self.allocate(3*0x1458))
            self.put(output+0x40d8,self.allocate(3*0x8a0))
            self.put(self.root+0x8160,self.allocate(3*0x1b0))
            self.range=self.get(self.root+0x8160)+2*0x1b0
            self.addresses[0x8160,2]=self.range
            self.put(self.range,0x4a5fc0)
            assert self.get(0x4a5fc0+0x58)==0x35cfe0
            self.guid=self.allocate(0x80)
            for k in (0x3498,0xf388,0xf488,0x1a7e0):
                self.add(self.device+k,(self.count,k))
            for k in (0x200,0xf8,0x518,0x4308,0x4238,0xec8):
                self.add(self.input+2*0x4c00+k,(2,k))
            for p,base,offsets in ((self.get(cfg+0x6698),2*0x1458,(0xc0,0x250)),
                                   (self.get(output+0x40d8),2*0x8a0,(0x318,0x4a8)),(cfg,0,(0x1378,))):
                for k in offsets:
                    self.add(p+base+k,(4,k))
        for i in range(count):
            self.connect(i)

    def add(self,addr,key):
        self.links[key]=addr
        self.put(addr,self.access)
        self.getters[addr]=key

    def start(self,*_):
        assert self.arg(1)==self.obj and self.arg(2)==self.status
        self.put(self.arg(0)+0xd8,self.params)
        self.put(self.arg(0)+0xd0,1,4)
        self.ret()

    def connect(self,i):
        # 356280 first invokes 349670. Run the actual channel loops from the
        # enabled setting through impedance, then coupling through bandwidth.
        # The per-channel bias portion preceding 356400 is traced separately.
        s=STACK-8
        self.u.reg_write(rsp,s)
        for j,x in enumerate([self.device,self.obj,0,self.settings,self.outputs]):
            self.put(s+j*8,x)
        for r,x in dict(rbx=self.root,r15=i,r13=i*0x58,rbp=self.status).items():
            self.u.reg_write(regid(r),x)
        self.run(0x3497f0,0x3498d0,10000)
        self.u.reg_write(rsp,s)
        for j,x in enumerate([0,self.device,self.settings,0,0,self.outputs]):
            self.put(s+j*8,x)
        for r,x in dict(rbx=i,r12=self.root,r14=i,r15=self.obj,r13=self.status).items():
            self.u.reg_write(regid(r),x)
        self.u.reg_write(regid('rbp'),i*0x74)
        if i==2:
            # Preserve the actual slot==2 && count==3 branch, its call to
            # 36f650 and its stack flag for range and coupling registration.
            self.put(s+0x20,self.guid)
            self.u.reg_write(regid("rdx"),self.count)
            self.run(0x3564b9,0x356400,30000)
            assert self.u.reg_read(rsp)==s
            assert self.get(self.range+0x168,4)==2 and self.get(self.range+0x188,4)==1
            assert self.get(self.range+0x190)==self.links[self.count,0x3498]
            assert self.get(self.range+0x170)==self.guid
        else:
            self.put(s+0x1c,0,4)
        self.run(0x356400,0x35649c,10000)
        assert self.get(self.addresses[0x81a0,i]+0x118,4)==int(i==2)
        for offset,_,_,_,k,pos in ROWS:
            addr=self.addresses[offset,i]
            assert self.get(addr+k)==self.base+i*0x74+pos,(hex(addr),hex(k),hex(self.get(addr+k)))

    def proxy(self,u,addr,*args):
        method=addr-0x600000
        p=self.arg(0)
        key=self.getters[p]
        if self.arg(1) in self.addresses.values() and method in (0x10,0x18,0x20):
            assert self.arg(2)==self.status
            return self.ret(p)
        if method in (0x20,0x28,0x30,0x38,0x40) and self.arg(1)==self.status:
            return self.ret(p+8)
        if method==0x20 and self.arg(2)==self.status:
            self.writes[key]=self.get(self.arg(1))
            return self.ret()
        if method==0x50:
            return self.ret(0)
        raise RuntimeError(key,method)

    def ext(self,u,addr,*args):
        if self.proxies[addr] in ('memcpy','memmove'):
            return self.copy(u,addr)
        super().ext(u,addr,*args)

    def evaluate(self,i,ohms,ac,filt,enabled,source,*,trigger_coupling=None):
        assert i in range(self.count) and source in range(self.count) and enabled in (0,1)
        assert ohms in (50,1000000) and ac in (0,1) and filt in (0,20,175)
        # Each analog path has a distinct name. The UTF-32 edge source is
        # resolved independently of whether this channel is saved.
        ptr=self.base+0x74*i
        self.writes.clear()
        self.u.mem_write(ptr,b'\xcd'*0x74)
        before=bytearray(self.u.mem_read(self.base,self.count*0x74))
        self.u.mem_write(self.actual+i*0x58,b'\xcd'*0x58)
        for (c,k),addr in self.links.items():
            x={0x12c8:enabled,0x720:bits(float(ohms)),0x618:10045 if ac else 10050,
               0x828:bits(float(filt)*1e6),0x2c60:0x2773}.get(k,0)
            if k in (0xbc8,0x3940):
                ident=source if c==self.count else c
                s=['0','1','TRIG'][ident].encode('utf-32-le')
                val=self.allocate(len(s)+4)
                self.u.mem_write(val,s)
                self.put(addr+8,val)
                self.put(addr+16,val+len(s))
                self.put(addr+32,val+len(s)+4)
            else:
                self.put(addr+8,x)
        if i==2:
            # Give the ordinary selectors conflicting inputs to verify the
            # TRIG-specific impedance and coupling controllers take priority.
            self.put(self.links[2,0x720]+8,bits(float(1000000 if ohms==50 else 50)))
            self.put(self.links[2,0x618]+8,10050 if ac else 10045)
            self.put(self.links[self.count,0x3498]+8,bits(float(ohms)))
            selector=trigger_coupling if trigger_coupling is not None else (10045 if ac else 10050)
            assert selector in (10045,10050,10067,10075,10477)
            self.put(self.links[self.count,0x3598]+8,selector)
            self.call(0x36d990,self.special,self.status)
            assert self.writes[2,0x720]==bits(float(ohms))
            self.put(self.links[2,0x720]+8,self.writes[2,0x720])
        for offset,_,_,entry,_,_ in ROWS:
            self.call(entry,self.addresses[offset,i],self.status)
        fields=bytes(self.u.mem_read(ptr+0x10,16))
        pos=i*0x74+0x10
        before[pos:pos+16]=fields
        # The bandwidth controller also clears its second, optional output.
        struct.pack_into('<I',before,i*0x74+0x50,0)
        assert self.u.mem_read(self.base,self.count*0x74)==before
        assert fp(self.get(self.actual+i*0x58))==ohms
        assert fp(self.get(self.actual+i*0x58+8))==(filt or (500 if ohms==50 else 300))*1e6
        assert self.get(self.actual+i*0x58+80,4)==enabled
        return fields


def check(directory):
    q=Inputs((directory/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes())
    total=kept=0
    for i in (0,1):
        for z in (50,1000000):
            for filt,band in ((20,6),(175,15),(0,19 if z==50 else 18)):
                for ac in (0,1):
                    for source in (0,1):
                        for enabled in (0,1):
                            record=q.evaluate(i,z,ac,filt,enabled,source)
                            assert struct.unpack('<4I',record)==(ac,z,band,enabled or int(source==i))
                            kept+=int(not enabled and i==source)
                            total+=1
    assert (total,kept)==(96,24)
    return total,kept


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit("usage: python3 tools/trace_input_binding.py NI_LINUX_DIRECTORY")
    n,k=check(Path(sys.argv[1]))
    print(f"Tomic inputs: {n} settings, {k} unsaved edge inputs retained by hardware configuration")
