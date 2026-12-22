"""Run the two-input Topaz rate and converter builders in private memory.

Only standalone NI-SCOPE 26.8 functions and test dependency values run.
No native extension or physical digitizer participates in this calculation.
"""
import sys,struct,re
from pathlib import Path
from trace_edge_levels import Builder,fp,regid,bits
from trace_calibration import STACK,rsp,READ_WRITE

class Clock(Builder):
    def __init__(self,d,inputs=2):
        super().__init__((d/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes())
        for addr in (0x37f440,0x37f450,0x37f2c0):
            self.hook(addr,self.allocated)
        self.params=self.allocate(0xe00)
        self.put(self.obj+0xd8,self.params)
        self.put(self.params+0x300,inputs,4)
        self.inputs=inputs
        self.put(self.obj+0xd0,1,4)
        self.table=self.params+0xa50
        assert self.get(0x4a15c0+0x78)==0x339ec0
        self.call(0x339ec0,self.obj,inputs,self.table,self.status)
        self.selected=self.allocate(0x40)
        self.clock=self.allocate(32)
        s='OnboardClock'.encode('utf-32le')
        t=self.allocate(len(s)+4)
        self.u.mem_write(t,s+bytes(4))
        for i,n in enumerate((t,t+len(s),0,t+len(s)+4)):
            self.put(self.clock+i*8,n)
        self.enable=self.vector(0x1e8,0x500)
        for pos in (0xe8,0x100,0x118,0x120,0x128,0x138,0x158,0x160,0x168,0x178,0x1d8,0x1e0):
            self.dep_value(pos,0)
        self.divisor=self.storage(0x188)
        self.outRate=self.storage(0x190)
        self.storage(0x1a0)
        self.use=self.allocate(0x380)
        self.put(self.use+0xd0,1,4)
        self.put(self.use+0xd8,self.params)
        self.put(self.use+0xe0,self.enable)
        self.put(self.use+0x100,self.pin(0x200))
        self.vector(0x108,0x300,self.use)
        self.vector(0x128,0x400,self.use)

        self.rates=self.allocate(0x180)
        self.put(self.rates,0x4a5e50)
        self.put(self.rates+0xd0,1,4)
        self.put(self.rates+0xd8,self.params)
        self.put(self.rates+0xe0,self.enable)
        self.put(self.rates+0xe8,self.enable+8*self.inputs)
        for pos in (0x108,0x118,0x120,0x128):
            self.put(self.rates+pos,self.pin(0x800+pos))
        self.active=self.allocate(0x108)
        self.mode=self.allocate(0x380)
        self.put(self.mode+0xd0,1,4)
        self.put(self.mode+0xd8,self.params)
        # Both builders consume a copy of the selected table. Property
        # callbacks are replaced by a private, non-reusing arena.
        self.put(self.mode+0x158,self.pin(0x200))
        self.put(self.mode+0x138,self.enable)
        self.put(self.mode+0x140,self.enable+8*self.inputs)
        for pos in range(0xe0,0x138,8):
            self.put(self.mode+pos,self.pin(0x600+pos))
        self.u.mem_protect(0x4a9000,0x4000,READ_WRITE)
        self.u.reg_write(rsp,STACK)
        self.run(0x151a30,0x151a9e)
        self.u.reg_write(rsp,STACK)
        for r,value in [('rdi',0),('rsi',2),('rdx',self.params+0xa80),('rcx',self.status)]:
            self.u.reg_write(regid(r),value)
        self.run(0x33c060,0x33c0b4)
        assert self.get(self.params+0xa88)==0x4a9ca0 and self.get(self.params+0xa90)==14

    def pin(self,tag):
        v=self.allocate(24)
        self.put(v,self.access)
        self.getters[v]=tag
        return v

    def vector(self,slot,base,obj=None):
        obj=obj or self.obj
        v=self.allocate(8*self.inputs)
        self.put(obj+slot,v)
        self.put(obj+slot+8,v+8*self.inputs)
        self.put(obj+slot+24,v+8*self.inputs)
        for i in range(self.inputs):
            self.put(v+8*i,self.pin(base+i))
        return v

    def ext(self,u,addr,*_):
        if self.proxies[addr] in ('memmove','memcpy'):
            return self.copy(u,addr)
        raise AssertionError(self.proxies[addr])

    def proxy(self,u,addr,*_):
        v=self.arg(0)
        method=addr-0x600000
        if method in (0x10,0x18):
            assert self.arg(2)==self.status and self.arg(1) in (self.obj,self.rotate)
            return self.ret(self.nodes[v])
        k=self.getters[v]
        if k==0x100 and method==0x28:
            return self.ret(self.clock)
        if k==0x200 and method==0x20:
            return self.ret(self.selected)
        if method==0x48:
            assert k in (0x908,0x918)
            return self.ret(v+8)
        if method==0x50:
            return self.ret(0)
        if method in (0x20,0x38) and self.arg(1)==self.status:
            return self.ret(v+8)
        if method==0x20 and self.arg(2)==self.status:
            p=self.arg(1)
            if k==0x1e0:
                self.put(self.selected,self.get(p))
                u.mem_write(self.selected+8,bytes(u.mem_read(p+8,40)))
                self.receipt=self.rows(self.selected)
            elif 0x400<=k<0x410 or k==0x928:
                self.writes[k]=self.numbers(p)
            else:
                self.writes[k]=self.get(p,8 if k in (0xe8,0x158,0x908) else 4)
                self.put(v+8,self.writes[k])
            return self.ret()
        raise AssertionError((hex(k),hex(method)))

    def numbers(self,p):
        a,b=self.get(p),self.get(p+8)
        assert 0<=b-a<=16 and (b-a)%4==0
        return tuple(self.get(i,4) for i in range(a,b,4))

    def rows(self,p):
        assert self.get(p+40,4)==1
        a,b=self.get(p+8),self.get(p+16)
        assert 0<b-a<=16*56 and (b-a)%56==0
        return tuple((self.get(i,4),self.get(i+4,4),self.get(i+8,4),self.numbers(i+16),
                      self.get(i+48,4)) for i in range(a,b,56))

    def piece(self,lo,hi,**registers):
        self.u.reg_write(rsp,STACK-8)
        for r,v in registers.items():
            self.u.reg_write(regid(r),v)
        self.run(lo,hi,50000)

    def bind_flags(self):
        # Identify the two dependency nodes by registration arguments
        # and verify the base offsets of their read-only interfaces.
        bank=self.allocate(0x1a900)
        for pc,stop,attr,offset,begin,end,field in (
                (0x1c3b3e,0x1c3b5a,0x1a44,0x157c8,0x19bb7a,0x19bbb2,0xf0),
                (0x1c3b63,0x1c3b82,0x1a45,0x158c8,0x19c81e,0x19c856,0xf8)):
            self.piece(pc,stop,rbx=bank)
            assert self.arg(0)==attr and self.arg(1)==bank+offset
            self.piece(begin,end,rbx=bank+offset)
            assert 0x45e000<self.get(bank+offset+field)<0x45e800
        self.rotate=self.allocate(0x180)
        self.put(self.rotate+0xd0,1,4)
        self.put(self.rotate+0xf8,self.pin(0xa00))
        self.nodes={bank+0x158b8:self.dep[0x1d8],bank+0x159c0:self.pin(0xa01),
                    bank+0x1a40:self.pin(0xa02),bank+0x1a7e0:self.dep[0x1e0]}
        for node in self.nodes:
            self.put(node,self.access)
        # Keep the actual getter calls and operand writes in both NI
        # association routines. The notification graph is a test double.
        self.piece(0x35de31,0x35de88,r12=bank,r13=self.status,rbp=self.obj)
        self.piece(0x361c45,0x361c9f,rbp=bank,rbx=self.rotate,r12=self.status)
        assert self.get(self.obj+0x1d8)==self.get(self.rotate+0xe0)==self.nodes[bank+0x158b8]
        assert self.get(self.obj+0x1e0)==self.nodes[bank+0x1a7e0]
        assert self.get(self.rotate+0xe8)==self.nodes[bank+0x159c0]
        assert self.get(self.rotate+0xf0)==self.nodes[bank+0x1a40]

    def rotation(self,on,peer,source):
        # Raw selectors only. Do not infer a calibrated time or register
        # value from this independent sample-rotation enable bit.
        for off,value in ((0xe0,on),(0xe8,peer),(0xf0,source)):
            self.put(self.get(self.rotate+off)+8,value,4)
        assert self.get(0x4a67a0+0x58)==0x361b10
        self.writes={}
        self.call(0x361b10,self.rotate,self.status)
        assert self.writes=={0xa00:int(on==1 and not peer and source not in (0x27f6,0x2834,0x28a1))}

    def active_inputs(self):
        assert self.get(0x4a61c0+0x58)==0x356e90
        self.put(self.active+0xd8,self.params)
        self.put(self.active+0xe0,self.enable)
        self.put(self.active+0x100,self.get(self.mode+0xe0))
        self.call(0x356e90,self.active,self.status)

    def calculate_rate(self):
        assert self.get(0x4a5ec8+0x60)==0x35fa10
        self.call(0x35fa10,self.obj,self.status)

    def issue(self,divide,mask=3,force=0):
        for i in range(self.inputs):
            self.put(self.get(self.enable+i*8)+8,(mask>>i)&1,4)
        self.dep_value(0x138,2.5e9/divide)
        self.dep_value(0x1d8,force)
        self.writes={}
        self.receipt=None
        # Virtual two-input branch. Boundary values are provided by
        # the test. Execute the NI factor, clock and converter math.
        self.put(self.get(self.rates+0x108)+8,bits(1.25e9))
        self.put(self.get(self.rates+0x118)+8,65536)
        assert self.get(0x4a5e50+0x58)==0x3580d0
        self.call(0x3580d0,self.rates,self.status)
        self.dep_value(0xf8,fp(self.writes[0x908]))
        self.dep_value(0x128,self.writes[0x918])
        self.dep_value(0x178,self.writes[0x920])
        self.calculate_rate()
        assert self.get(0x4a6230+0x58)==0x35c180
        self.call(0x35c180,self.use,self.status)
        assert self.get(0x4a5f50+0x58)==0x35cc60
        # This property counts enabled channels. A one-channel fixture here
        # silently doubles the product later programmed by the NI kernel.
        self.active_inputs()
        assert self.writes[0x6e0]==sum((mask>>i)&1 for i in range(self.inputs))
        self.call(0x35cc60,self.mode,self.status)
        return self.get(self.divisor,4),self.receipt,self.writes


def dmf_ids(directory):
    # NI still distributes the two legacy attribute definitions separately.
    # Verify both names and numerical forms against the dispatch arguments.
    legacy=(directory/'files/usr/include/niScopeObsolete.h').read_text(encoding='latin1')
    for name,offset in [('ENABLED',383),('NUMBER_OF_WAVEFORMS',384)]:
        number=1150000+offset
        expression=(rf'^#define\s+NISCOPE_ATTR_WFM_AVG_{name}\s+'
                    rf'\(IVI_SPECIFIC_PUBLIC_ATTR_BASE\s*\+\s*{offset}L\)'
                    rf'\s*//\s*{number}\s*\(0x{number:x}\)\s*$')
        assert len(re.findall(expression,legacy,re.M))==1,name
    from trace_probe_route import DMF
    from trace_calibration import Machine,READ_EXEC
    blob=(directory/'files/usr/lib/x86_64-linux-gnu/libniscopedmf2u.so.26.8.0').read_bytes()
    m=Machine(blob,DMF)
    m.u.mem_map(0xde000,0x1000,READ_EXEC)
    m.u.mem_write(0xde000,blob[0xde000:0xdf000])
    for start,end,a,b,kind in ((0xde30b,0xde326,0x118daf,0x1a44,1),
                               (0xde338,0xde353,0x118db0,0x1a45,3)):
        m.run(start,end)
        assert [m.arg(i) for i in range(1,5)]==[a,b,2,kind]
    for base,pc in [(0x1932b4,0x9f270),(0x1938a0,0xa00ed)]:
        offset=base+4*(0x118daf-0x118c74)
        assert base+struct.unpack_from('<i',blob,offset)[0]==pc


def check(directory):
    dmf_ids(directory)
    # Base frequency and allowed clocks are independent test inputs.
    # Two enabled analog inputs, both states of the waveform averaging
    # attribute, and no rate above the 5160 two-input real-time rating.
    divisors=sorted({1,*range(2,130,2),*[2*n for n in (
        125,250,500,625,1000,1250,2500,3125,5000,6250,12500,16382,16383)]})
    count=turns=0
    for inputs in (2,3):
        q=Clock(directory,inputs)
        q.bind_flags()
        for on in (0,1):
            for peer in (0,1,2):
                for src in (0x2773,0x2777,0x27a6,0x27f6,0x2834,0x28a1):
                    q.rotation(on,peer,src)
                    turns+=1
        for d in divisors:
            for flag in (0,1):
                divider,rows,w=q.issue(d,3,flag)
                factor=2 if flag or d==1 else 1
                mode=4 if factor==2 else 0
                assert divider==d*factor//2 and w[0x928]==(1,2)
                assert (fp(w[0x908]),w[0x918],w[0x920])==(2.5e9,32768,2)
                assert fp(w[0xe8])==fp(q.get(q.outRate))==2.5e9/d
                assert (w[0x118],fp(w[0x158]),w[0x160],w[0x168])==(d,2.5e9,d,1)
                # The table also contains unused rows. Verify which ones
                # are actually bound to the enabled channel dependencies.
                for i in (0,1):
                    used=(2*i,2*i+1) if mode==4 else (2*i,)
                    assert (i,factor,mode,used,2*i) in rows
                    assert w[0x400+i]==used and w[0x300+i]==2*i
                if inputs==3:
                    assert not w[0x402] and 0x302 not in w
                actual=tuple(w[key] for key in range(0x6e8,0x738,8))
                assert actual==(mode,32,8*factor,int(factor==2),2//factor,mode,0,2,1,0),actual
                count+=1
    print(f'NI expert: {count} rate / ADC paths and {turns} sample-rotation paths passed')
    print('Two inputs, D=1 -> mode 4, divider 1. D=2n -> WFM_AVG disabled: mode 0 / n, enabled: mode 4 / D')


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python tools/trace_rate_binding.py NI_LINUX_DIRECTORY')
    check(Path(sys.argv[1]))

