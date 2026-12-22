"""Execute NI's two-comparator trigger level builder on a virtual CPU.

Only the product constants and the math/selection instructions are original
code. Dependencies, tEEPromID composition, and calibration values are mocked.
The independent key check is tools/trace_control_keys.py. No device access.
"""
import io
import struct
import sys
from pathlib import Path
from elftools.elf.elffile import ELFFile
from trace_calibration import Machine, EXPERT, READ_EXEC, regid, rip


def bits(x):
    return struct.unpack('<Q',struct.pack('<d',x))[0]


def fp(x):
    return struct.unpack('<d',struct.pack('<Q',x))[0]


class Builder(Machine):
    def __init__(self,blob):
        super().__init__(blob,EXPERT)
        self.u.mem_map(0x100000,0x400000,READ_EXEC)
        self.u.mem_write(0x100000,blob[0x100000:0x500000])
        elf=ELFFile(io.BytesIO(blob))
        rela=elf.get_section_by_name('.rela.plt')
        dyn=elf.get_section(rela['sh_link'])
        base=elf.get_section_by_name('.plt')['sh_addr']
        self.proxies={}
        for i,rel in enumerate(rela.iter_relocations()):
            self.proxies[base+16*(i+1)]=dyn.get_symbol(rel['r_info_sym']).name
        self.hook(base,self.ext,base+16*len(self.proxies))
        self.u.mem_map(0x600000,4096,READ_EXEC)
        self.hook(0x600000,self.proxy,0x600fff)
        self.params=self.allocate(0x700)
        self.put(self.obj+0xd8,self.params)
        self.access=self.allocate(0x200)
        for i in range(0,0x200,8):
            self.put(self.access+i,0x600000+i)
        self.dep={}
        self.tags={}
        self.getters={}
        self.writes={}
        self.reads=[]
        self.levels={}
        # Product attributes in the common branch of tTomicAttributes:
        # instruction operands at 0x34050d and 0x3404da.
        assert self.get(0x39b310,4)==4095 and self.get(0x3b6d10,4)==65536
        assert self.get(0x39b2d0,4)==self.get(0x39b2d8,4)==0
        self.put(self.params+0x4b0,4095,4)
        self.put(self.params+0x208,65536,4)
        self.put(self.params+0x300,3,4)
        # 0x34059a and 0x3405ac: default hysteresis in units of nominal range.
        assert fp(self.get(0x39b3e8))==0.025
        self.put(self.params+0x620,self.get(0x39b3e8))

    def dep_value(self,pos,x):
        if pos not in self.dep:
            addr=self.allocate(16)
            self.dep[pos]=addr
            self.getters[addr]=pos
            self.put(self.obj+pos,addr)
            self.put(addr,self.access)
        self.put(self.dep[pos]+8,bits(x) if isinstance(x,float) else x)

    def storage(self,pos):
        addr=self.allocate(8)
        self.put(self.obj+pos,addr)
        return addr

    def ext(self,u,addr,*_):
        name=self.proxies[addr]
        dest=self.arg(0)
        if 'create' in name and 'Identifier' in name:
            kind=name.split('create')[1].split('Identifier')[0]
            self.tags[dest]={kind:self.arg(1)&0xffffffff}
        elif 'tEEPromIDC1' in name:
            self.tags[dest]={'field':self.get(self.arg(1),4)}
        elif 'tEEPromIDpl' in name:
            one,two=(self.tags[self.arg(i)] for i in (1,2))
            assert not set(one)&set(two)
            self.tags[dest]={**one,**two}
        else:
            raise RuntimeError(name)
        self.ret(dest)

    def proxy(self,u,addr,*_):
        caller=self.getters[self.arg(0)]
        method=addr-0x600000
        if method in (0x98,0xd0):
            self.read(caller,method)
        elif method==0x50:
            self.ret(0)
        elif method in (0x38,0x40):
            self.ret(self.arg(0)+8)
        elif method==0x20:
            if self.arg(1)==self.status:
                self.ret(self.arg(0)+8)
            else:
                assert self.arg(2)==self.status
                self.writes[caller]=self.get(self.arg(1))
                self.ret()
        else:
            raise RuntimeError((hex(caller),hex(method)))


class Levels(Builder):
    def read(self,caller,method):
        assert caller==0x1b8
        tag=self.tags[self.arg(1)]
        self.reads.append(tag)
        assert tag['field']==10 and tag['Dac']==int(method==0xd0)
        x=self.levels[tag['Threshold']][tag['Dac']]
        if method==0xd0:
            self.u.reg_write(regid('xmm0'),struct.unpack('<I',struct.pack('<f',x))[0])
            self.ret()
        else:
            self.ret(x)

    def evaluate(self,channel,rising,scale,offset,level,defaults=False,nominal=None,requested=None,levels=None,*,width_v=0.,reject_high=False):
        self.reads=[]
        self.writes={}
        self.levels=levels or {10469:(2066,2672.),10470:(2011,2794.)}
        nominal = scale if nominal is None else nominal
        requested = offset if requested is None else requested
        for pos,x in [(0xe0,0x2773),(0x100,int(rising)),(0x120,nominal),(0x128,requested),
                      (0x130,scale),(0x138,offset),(0x140,channel),(0x1d0,10050)]:
            self.dep_value(pos,x)
        for pos in (0xf0,0x118,0x170,0x180,0x190,0x1a0,0x1b0,0x1b8):
            self.dep_value(pos,0)
        mode,low,high=[self.storage(i) for i in (0x108,0x1c0,0x1c8)]
        self.call(0x356e10,self.obj,self.status)
        assert self.get(mode,4)==2 and self.writes[0xf0]&0xffffffff==10469+int(rising)
        inputs=[level,level]
        assert width_v==0. or (defaults and 0.<width_v<nominal)
        if defaults:
            self.dep_value(0x118,width_v)
            self.dep_value(0xf0,10469+int(rising))
            self.dep_value(0x170,level)
            hi,lo=requested+nominal/2,requested-nominal/2
            self.u.reg_write(regid('xmm0'),bits(hi))
            self.u.reg_write(regid('xmm1'),bits(lo))
            width,upper,lower=[self.allocate(8) for _ in range(3)]
            self.put(width,bits(width_v))
            self.call(0x35fe50,self.obj,width,upper,lower,self.status)
            inputs=[fp(self.get(x)) for x in (upper,lower)]
            h=width_v or (hi-lo)*0.025
            if width_v:
                assert lo <= (level-h if rising else level) and (level if rising else level+h) <= hi
                assert fp(self.get(width))==width_v
            assert inputs==([level,max(level-h,lo)] if rising else [min(level+h,hi),level]),inputs
        self.thresholds=tuple(inputs)
        for i,v in enumerate(inputs,1):
            self.u.reg_write(regid('xmm'+str(i)),bits(v))
        self.call(0x358540,self.obj,self.status)
        observed=(self.get(low,4),self.get(high,4))
        expected_keys=[dict(field=10,Dac=k,Channel=channel,Threshold=t,Edge=10280 if rising else 10171)
                       for t in (10469,10470) for k in (1,0)]
        assert self.reads==expected_keys,(self.reads,expected_keys)
        values=[]
        for i,(center,slope) in enumerate(self.levels.values()):
            x=inputs[1-i]
            if reject_high:
                # NI-SCOPE applies a negative comparator scale but keeps
                # the same keys and digital hysteresis margin.
                x=2*offset-x
            if rising and i==0:
                x-=(scale/slope)*slope*0.0275
            if not rising and i==1:
                x+=(scale/slope)*slope*0.0275
            values.append(min(4095,max(0,int(center-(offset-x)*(slope/scale)+0.5))))
        assert observed==tuple(values),(observed,values)
        assert [self.writes[i]&0xffffffff for i in (0x1b0,0x1a0)]==values
        return observed


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python3 tools/trace_edge_levels.py NI_LINUX_DIRECTORY')
    obj=Path(sys.argv[1])/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0'
    b=Levels(obj.read_bytes())
    cases=0
    for channel in (0,1):
        for rising in (False,True):
            for scale in (0.05,0.5,1.0,4.91,10.04):
                for shift in (-0.09,0,0.09):
                    for level in (-0.41,-0.135,0.0,0.13,0.37):
                        for defaults in (False,True):
                            b.evaluate(channel,rising,scale,shift*scale,(shift+level)*scale,defaults)
                            cases+=1
    print(f'NI virtual edge: {cases} cases, threshold keys, high and low DACs and polarity passed')
