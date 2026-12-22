"""NI 26.8 comparator input, direction, TDC and auxiliary field bindings.

Use virtual memory only. Attribute flags, synthetic channel names, counts,
and stand-ins for change callbacks are provided by this test. Never select
an external signal or attempt to send a command to a digitizer.
"""
from trace_edge_binding import Attached
from trace_calibration import rip,rsp,STACK,regid
import json
import struct
import sys

from trace_analog_delay import Timing
from trace_edge_path import Analog
from trace_frontend_commit import input_vector, adc_vector
from pathlib import Path


class Routing(Attached):
    def attributes(self,count):
        start=self.allocate(0x1b000)
        self.params=start+0x1a7f0
        dev=self.allocate(0x100)
        self.put(dev+0x18,0x76d0c4c4,4)
        self.put(dev+0x20,count,4)
        for pos in (0x320,0x348,0x370,0x3a0):
            p=self.allocate(128)
            for i,n in enumerate((p,p,0,p+128)):
                self.put(self.params+pos+i*8,n)
        sp=STACK-8
        for name,v in [('rsp',sp),('rbp',self.status),('rbx',sp+0x30),('r15',start),('r12',dev)]:
            self.u.reg_write(regid(name),v)
        # Execute the trigger-specific portion of the attributes initializer
        # and its product branch. Skip unrelated property vectors.
        self.run(0x3404b6,0x34078b,20000)
        self.run(0x34107a,0x34130f,15)
        self.run(0x341328,0x3413d2,5000)
        for pos,fmt,expected in (
                (0x320,'5I',(10099,10230,10401,10292,10150)),
                (0x348,'3I',(10050,10067,10075)),
                (0x370,'5I',(10045,10050,10067,10075,10477)),
                (0x3a0,'4d',(50.,1e-13,1000000.,1e-13))):
            p=self.get(self.params+pos)
            length=self.get(self.params+pos+8)-p
            assert length==struct.calcsize('<'+fmt)
            assert struct.unpack('<'+fmt,self.u.mem_read(p,length))==expected
        assert self.get(self.params+0x300,4)==self.get(self.params+0x398,4)==count
        assert self.get(self.params+0x618,4)==1

    def routed(self,names=('0','1','Ext')):
        count=len(names)
        assert count in (2,3) and len(set(names))==count
        self.attributes(count)
        self.names=names
        for pos in (0x37f440,0x37f450,0x37f2c0):
            self.hook(pos,self.allocated)
        self.settings=self.allocate(0x700)
        self.graph=self.allocate(0x26000)
        self.root=self.allocate(0x9900)
        self.obj=self.root+0x6730
        self.outputs={}
        self.providers={}
        self.updated={}
        # Omit notification registration and unrelated sibling builders.
        # The TDC binding is independently exercised in BoundTiming.
        for addr in (0x35a220,0x295150,0x29a080,0x367020,0x35a060):
            self.hook(addr,lambda *_:self.ret())
        self.hook(0x2461d0,self.context)
        self.hook(0x345110,lambda u,*_:u.reg_write(rip,0x34505d))
        self.put(self.graph+0x30,self.graph+0x20000)
        for i in range(3):
            self.put(self.graph+0x20000+i*8,self.graph+0x21000+0x1000*i)
        for addr in (0x2c60,0x3c60,0x41d8,0x40d8,0x16d60,0x17940,0x17c70,0x17a10,0x17d40,
                     0x16c98,0x19440,0x19120,0x19510,0x191e8,0x3b50,0x3fd8,0x3ec8,0x43d8,0x42d8,0x3598,
                     0x3a40,0x37e8,0x192b0,0x3498,0xe478,0x3940,0x3db8,0x4dd0,0x16bd0,0x21bc8,0x22bc8,0x23bc8):
            self.put(self.graph+addr,self.access)
        obj=self.root+0x90a0
        for start,end,bound,num,cap in ((0x100,0x108,0x118,count*8,24),(0x130,0x138,0x148,0,16)):
            arr=self.allocate(cap)
            self.put(obj+start,arr)
            self.put(obj+end,arr+num)
            self.put(obj+bound,arr+cap)
        self.put(self.root+0x91f8,0x4a7500)
        self.call(0x356770,self.root,self.params,self.graph,self.params,self.settings,0,0,self.status)
        for key in self.offsets:
            self.storage(key)
        for dest,pos,offset in [(0x6120,0x100,0x3b4),(0x5cd8,0xf0,0x3b8),(0x90a0,0x150,0x3bc),(0x5dd0,0x100,0x3c4),(0x91f8,0xf8,0x3c8),(0x5dd0,0x108,0x3ec)]:
            assert self.get(self.root+dest+pos)==self.settings+offset
        p=self.get(obj+0x130)
        assert self.get(obj+0x138)==p+4*(count+1)
        assert [self.get(p+4*i,4) for i in range(count+1)]==[*range(count),8]
        for i,name in enumerate(names):
            self.text(0x21bc8+0x1000*i,name)

    def context(self,*_):
        self.put(self.arg(0)+0xd8,self.params)
        self.put(self.arg(0)+0xd0,1,4)
        self.ret()

    def proxy(self,u,addr,*args):
        this=self.arg(0)
        off=addr-0x600000
        if self.graph<=this<self.graph+0x26000:
            key=this-self.graph
            assert off in (0x10,0x18,0x20)
            if key not in self.providers:
                p=self.allocate(56)
                self.put(p,self.access)
                self.providers[key]=p
                self.outputs[p]=key
            return self.ret(self.providers[key])
        if this in self.outputs:
            key=self.outputs[this]
            assert off in (0x20,0x28,0x38,0x40),(hex(key),hex(off))
            if self.arg(1)==self.status:
                return self.ret(this+8)
            assert self.arg(2)==self.status
            self.updated[key]=self.get(self.arg(1),4)
            if key==0x16c98: self.put(this+8,self.updated[key],4)
            return self.ret()
        return super().proxy(u,addr,*args)

    def text(self,key,value):
        p=self.providers[key]+8
        text=value.encode('utf-32-le')
        start=self.allocate(len(text)+4)
        self.u.mem_write(start,text)
        self.put(p,start)
        self.put(p+8,start+len(text))
        self.put(p+24,start+len(text)+4)

    def ext(self,u,addr,*args):
        name=self.proxies[addr]
        if name in ('memcpy','memmove'):
            return self.copy(u,addr)
        return super().ext(u,addr,*args)

    def attr(self,key,value):
        self.put(self.providers[key]+8,value,4)

    def select(self,name,rising,terminal,filterID,aux):
        self.updated={}
        self.attr(0x2c60,0x2773)
        self.attr(0x3a40,10280 if rising else 10171)
        self.attr(0xe478,aux)
        self.attr(0x3598,filterID)
        self.text(0x3940,name)
        self.u.mem_write(self.providers[0x3498]+8,struct.pack('<d',terminal))
        self.call(0x266050,self.root+0x6120,self.status)
        self.call(0x2665f0,self.root+0x5cd8,self.status)
        self.call(0x374470,self.root+0x90a0,self.status)
        self.call(0x266cd0,self.root+0x91f8,self.status)
        self.call(0x263a40,self.root+0x5dd0,self.status)

    def route(self,name,rising,terminal=1000000,filterID=10050,aux=0x27f6):
        source=self.names.index(name)
        assert (source in (0,1) or (source==2 and name=="TRIG")) and terminal in (50,1000000)
        before=bytes(self.u.mem_read(self.settings,0x700))
        self.select(name,rising,terminal,filterID,aux)
        expected=bytearray(before)
        coupling={10050:1,10045:2,10067:4,10075:3,10477:6}[filterID]
        struct.pack_into('<3I',expected,0x3b4,rising,2,source)
        struct.pack_into('<2I',expected,0x3c4,0,coupling)
        struct.pack_into('<I',expected,0x3ec,1 if terminal==50 else 2)
        assert self.u.mem_read(self.settings,len(expected))==expected
        assert self.updated[0x16c98]==self.updated[0x16bd0]==source
        assert self.updated[0x16d60]==rising
        return bytes(self.u.mem_read(self.settings+0x3b4,24)),bytes(self.u.mem_read(self.settings+0x3ec,4))


class BoundTiming(Timing):
    def ext(self,u,addr,*args):
        if self.proxies[addr]=='strlen':
            assert self.get(self.arg(0),1)==0
            return self.ret()
        return super().ext(u,addr,*args)

    def connect(self):
        self.hook(0x37f2e0,self.allocated)
        self.hook(0x37f310,lambda *_:self.ret())
        self.hook(0x37f440,self.allocated)
        for first,last in [(0x2061bd,0x2061fd),(0x1fd0d9,0x1fd0f1),(0x1fd419,0x1fd431)]:
            self.hook(first,lambda u,*_,stop=last:u.reg_write(rip,stop))
        self.root=self.allocate(0x7da0)
        self.config=self.allocate(0x700)
        self.call(0x2ce520,self.root+0x53d8,self.config+0x3a8)
        self.dep_value(0xe8,0)
        self.dep_value(0xe0,0)
        for reg,v in [('rbx',self.obj),('r12',self.root),('r13',self.status),('rax',self.dep[0xe0]),('rsp',STACK-8)]:
            self.u.reg_write(regid(reg),v)
        self.run(0x35a26c,0x35a2a1,5000)
        self.out=self.get(self.obj+0xe8)
        setter=self.get(self.get(self.out)+32)
        assert setter==0x1e6400 and self.get(self.get(self.out+16)+8)==self.config+0x3c0
        self.hook(setter,self.collect)

    def collect(self,u,*_):
        if self.arg(0)==self.out:
            self.writes[0xe8]=self.get(self.arg(1),4)

    def field(self,mode,lo,hi):
        expected=bytearray(b'\xcd'*0x700)
        self.u.mem_write(self.config,bytes(expected))
        self.tdc(mode,lo,hi)
        struct.pack_into('<I',expected,0x3c0,int(mode in (0x2773,0x2777)))
        assert self.u.mem_read(self.config,len(expected))==expected
        return bytes(self.u.mem_read(self.config+0x3c0,4))


def kernel(directory,row,levels,settings,terminal):
    sim=Analog(directory)
    q=sim.q
    for ch in range(2):
        input_vector(q,ch,row)
    adc_vector(q)
    q.u.mem_write(q.b+0x3a8,struct.pack('<21I',*sim.trigger))
    q.u.mem_write(q.b+0x3a8,levels+settings)
    q.u.mem_write(q.b+0x3ec,terminal)
    q.defaults()
    return [(op,x,y) for op,x,y in q.section() if op in ('W','T')]


def check(directory):
    blob=(directory/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes()
    rows=json.loads((Path(__file__).resolve().parents[1]/'tests/tomic-frontend.json').read_bytes())['rows']
    row=next(r for r in rows if r[0]==1000000 and r[1]==1 and r[3:5]==[0,0])
    timing=BoundTiming(blob)
    timing.connect()
    for mode in (0x2773,0x2777,0x27f6,0x27a6):
        for lo,hi in ((80,180),(61,198)):
            timing.field(mode,lo,hi)
    tests=steps=0
    for names in (('0','1'),('0','1','Ext'),('Second','First','Other')):
        q=Routing(blob)
        q.routed(names)
        for source in (0,1):
            for rising in (False,True):
                q.u.mem_write(q.settings,b'\xcd'*0x700)
                q.evaluate(source,rising,1.,0.,0.,True)
                levels=bytes(q.u.mem_read(q.settings+0x3a8,12))
                for ohms in (50,1000000):
                    for filt in (10050,10067,10075):
                        for aux in (0x27f6,0x2773):
                            q.u.mem_write(q.settings+0x3b4,b'\xcd'*0x40)
                            settings,term=q.route(names[source],rising,ohms,filt,aux)
                            assert settings[12:16]==b'\xcd'*4
                            tests+=1
                if len(names)!=2:
                    continue
                # Compare to the old synthetic auxiliary settings. In this
                # path neither field should change the sequence of writes.
                old=struct.pack('<6I',rising,2,source,1,1,1)
                expected=kernel(directory,row,levels,old,struct.pack('<I',3))
                for ohms in (50,1000000):
                    settings,term=q.route(names[source],rising,ohms)
                    real=settings[:12]+timing.field(0x2773,80,180)+settings[16:]
                    current=kernel(directory,row,levels,real,term)
                    assert expected==current
                    steps+=len(current)
    print('NI trigger routes:',tests,'name and direction cases, 8 TDC cases,',steps,'kernel writes and waits')


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python tools/trace_trigger_binding.py NI_LINUX_DIRECTORY')
    check(Path(sys.argv[1]))
