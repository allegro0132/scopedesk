"""Trace the 0x74-byte Tomic channel settings in the pinned expert.

Isolated Linux code only. Synthetic output buffers and calibration values.
Run node creation, output association and the actual range, compensation
and offset stores. No OS transport, hardware service or power control.
"""
from pathlib import Path
import sys

import json
from trace_frontend import attributes, TOPAZ
from trace_offset_builder import Offset
from trace_vcap import CapBuilder
from trace_calibration import STACK, rip, rsp, regid

class Channels:
    def connect(self,count=2):
        assert count in (2,3)
        self.hook(0x37f2e0,self.allocated)
        self.hook(0x37f310,lambda *_:self.ret())
        if isinstance(self,CapBuilder):
            self.hook(0x37f440,self.allocated)
            self.hook(0x37f450,self.allocated)
        # Keep the actual stores and omit graph notification callbacks.
        for first,last in [(0x2061bd,0x2061fd),(0x1fd0d9,0x1fd0f1),(0x1fd419,0x1fd431)]:
            self.hook(first,lambda u,*_,stop=last:u.reg_write(rip,stop))
        self.hook(0x1e63b0,self.collect)
        self.hook(0x1e6400,self.collect)
        self.hook(0x1e6360,self.collect)
        # Reserve room for two or three analog nodes, then run the vector loop
        # with the original 0x2d0930 constructor and 0x2d1600 copy.
        self.issued={}
        self.root=self.allocate(0x7da0)
        self.config=self.allocate(0x700)
        self.base=self.allocate(count*0x1458)
        self.inputs=self.allocate(count*0x74)
        for j in range(3):
            self.put(self.config+0x4d0+8*j,self.inputs+(count*0x74 if j else 0))
            self.put(self.root+0x6698+8*j,self.base+(count*0x1458 if j==2 else 0))
        self.put(STACK+8,self.allocate(0x1458))
        self.execute(0x2d5e4a,0x2d6005,rbx=self.root,r13=self.config)
        assert self.get(self.root+0x66a0)==self.base+count*0x1458
        for i in range(count):
            p=self.base+i*0x1458
            start=self.inputs+i*0x74
            assert self.get(p)==start
            # First ten words include impedance, coupling and enabled.
            for col in range(10):
                assert self.get(p+16+0xc8*col)==start+4*col

    def execute(self,start,stop,**regs):
        self.u.reg_write(rsp,STACK-8)
        for reg,value in regs.items():
            self.u.reg_write(regid(reg),value)
        self.run(start,stop,500000)

    def collect(self,u,*_):
        pos=self.issued[self.arg(0)]
        self.writes[pos]=self.get(self.arg(1),4)

    def check(self,i,offset,pos):
        dest=self.get(self.obj+pos)
        assert self.get(self.get(dest+0x10)+8)==self.inputs+i*0x74+offset
        self.issued[dest]=pos

    def ext(self,u,addr,*args):
        if self.proxies[addr]=='strlen':
            assert self.get(self.arg(0),1)==0
            return self.ret(0)
        super().ext(u,addr,*args)

class Bias(Channels,Offset):
    def select(self,i):
        self.dep_value(0x1a8,0)
        self.execute(0x359d4a,0x359d51,r14=i)
        self.execute(0x359d6f,0x359d9e,r15=self.root,rbx=self.obj,rdx=self.status,rsi=self.obj)
        self.check(i,0x20,0x1a8)

class Cap(Channels,CapBuilder):
    def select(self,i):
        self.dep_value(0x158,0)
        self.execute(0x3598bd,0x3598c4,r13=i)
        self.execute(0x3598e7,0x3598ef,r12=self.root)
        self.execute(0x359925,0x359968,rbx=self.obj,rbp=self.status)
        self.check(i,0,0x150)
        self.check(i,8,0x158)

    def store_range(self,index):
        self.execute(0x35d57b,0x35d59d,rbp=self.obj,rbx=self.status,r12=index)

def check(directory):
    blob=(directory/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes()
    tables=attributes(blob,TOPAZ)
    catalog=Path(__file__).resolve().parents[1]/'tests/tomic-frontend.json'
    rows=json.loads(catalog.read_bytes())['rows']
    assert len(rows)==102
    bias,cap=Bias(blob),Cap(blob)
    for q in (bias,cap):
        q.connect()
    ids=cap.allocate(40)
    cap.put(cap.params+0x138,ids)
    for i,rid in enumerate(tables['rangeIDs']):
        cap.put(ids+i*4,rid,4)
    total=0
    for i in range(2):
        bias.select(i)
        cap.select(i)
        for z,span,limit,filt,ac,rid,_,_,_,_ in rows:
            key=tables['rangesVpp'].index(span)
            assert tables['rangeIDs'][key]==rid
            for q in (bias,cap):
                q.u.mem_write(q.inputs,b'\xcd'*(0x74*2))
            cap.store_range(key)
            cap.evaluate(i,round(1000*span),z,False,False,False)
            band=filt or (300 if z==1000000 else 500)
            setting=min(.125,limit)*(-1 if i else 1)
            actual=bias.evaluate(i,span,setting,float(z),band*1.e6,10045 if ac else 10050)
            # Every other channel and field must retain its sentinel.
            for q,expected in ((bias,{0x20:actual}),(cap,{0:rid,8:0x715a})):
                wanted=bytearray(b'\xcd'*(0x74*2))
                for rel,value in expected.items():
                    at=i*0x74+rel
                    wanted[at:at+4]=value.to_bytes(4,'little')
                assert q.u.mem_read(q.inputs,2*0x74)==wanted
            total+=1
    print('Tomic inputs: typed range, compensation, offset stores for',total,'paths, peers unchanged')


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python tools/trace_frontend_binding.py NI_LINUX_DIRECTORY')
    check(Path(sys.argv[1]))
